import XCTest
@testable import VocaretCore

@MainActor
final class DictationCloudStartupTests: XCTestCase {
    func testWarmNemotronShowsSpeechDuringCaptureAndCoversSlowCloud() async throws {
        let environment = ProcessInfo.processInfo.environment
        let longFixture = environment["VOCARET_REALTIME_LONG_LOCAL_FIXTURE"]
        let unavailableStorage = environment["VOCARET_REALTIME_UNAVAILABLE_STORAGE"] == "1"
        guard let fixturePath = longFixture ?? environment["VOCARET_REALTIME_FIXTURE"] else {
            throw XCTSkip("Opt-in synthetic audio replay with the cached Nemotron model")
        }
        let settings = SettingsStore.shared
        let cached = longFixture == nil
            ? NemotronEngine.hasCachedModel(in: settings.modelsDir)
            : NemotronEngine.hasCachedStreamingModel(in: settings.modelsDir)
        guard cached else { throw XCTSkip("Requires a local model cache; no download") }
        let engine = settings.asrEngine
        let language = settings.language
        let restrictions = settings.savedAutoLanguages
        let keepModel = settings.keepModelLoaded
        let keepHistory = settings.keepDictationHistory
        let pause = settings.pauseMediaWhileRecording
        defer {
            settings.asrEngine = engine
            settings.language = language
            settings.savedAutoLanguages = restrictions
            settings.keepModelLoaded = keepModel
            settings.keepDictationHistory = keepHistory
            settings.pauseMediaWhileRecording = pause
        }
        settings.asrEngine = "nemotron"
        settings.language = "auto"
        settings.autoLanguages = []
        settings.keepModelLoaded = true
        settings.keepDictationHistory = false
        settings.pauseMediaWhileRecording = false
        if longFixture == nil {
            await Transcriber.shared.preload()
        } else {
            let startup = ContinuousClock.now
            await Transcriber.shared.preloadForDictation()
            print("[realtime-replay] cached_startup=\(startup.duration(to: .now))")
            // Exercise a real interval longer than the batch model's idle timer.
            try await Task.sleep(for: .seconds(62))
            let ready = await NemotronEngine.shared.streamingIsReady(language: .auto)
            XCTAssertTrue(ready, "The local stream must be ready before the microphone starts")
        }

        let cases: [(engine: String, resumesCloud: Bool, finishesCloud: Bool, path: String, english: Bool)]
        if longFixture == nil {
            cases = [("nemotron", false, false, fixturePath, false),
                     ("soniox", false, false, fixturePath, false),
                     ("soniox", true, false, fixturePath, false),
                     ("soniox", false, true, fixturePath, false)]
        } else {
            let bilingual = environment["VOCARET_REALTIME_BILINGUAL_FIXTURE"].map {
                [("nemotron", false, false, $0, true)]
            } ?? []
            cases = [(unavailableStorage ? "soniox" : "nemotron", false, false, fixturePath, false)] + bilingual
        }
        for (mode, resumesCloud, finishesCloud, path, english) in cases {
            let fixture = URL(fileURLWithPath: path)
            let reader = try MeetingAudioFileReader(url: fixture)
            var audio: [Float] = []
            while let block = try reader.next() { audio += block }

            settings.asrEngine = mode
            let selecting = ContinuousClock.now
            if !unavailableStorage { await Transcriber.shared.selectEngine(mode) }
            let selectionDuration = selecting.duration(to: .now)
            XCTAssertLessThan(selectionDuration, .milliseconds(300), "Switching should reuse the prepared model")
            let cloudFinal = finishesCloud ? "Complete Soniox result." : nil
            let session = SilentCloudSession(finalText: cloudFinal)
            let microphone = StartupMicrophone()
            microphone.syntheticFile = fixture
            if unavailableStorage { microphone.fileStartError = CocoaError(.fileWriteOutOfSpace) }
            let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
                makeLiveSession: { _ in session }, loadSonioxKey: { "synthetic" })
            CaptureState.isActive = false
            var delivered: String?
            controller.transcriptDestination = { { delivered = $0 } }
            defer { controller.cancel(); HUD.shared.hide() }
            controller.toggle()
            let starting = ContinuousClock.now
            while controller.state != .recording, starting.duration(to: .now) < .seconds(1) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(controller.state, .recording)
            if unavailableStorage { XCTAssertNil(microphone.url) }

            let began = ContinuousClock.now
            var firstCaption: Duration?
            var updatesAfterRollingWindow = 0
            var lastText = ""
            for start in stride(from: 0, to: audio.count, by: 640) {
                microphone.feed(Array(audio[start..<min(start + 640, audio.count)]))
                try await Task.sleep(until: began.advanced(by: .seconds(Double(start + 640) / 16_000)), clock: .continuous)
                let text = HUD.shared.model.partialText
                if firstCaption == nil, !text.isEmpty {
                    firstCaption = began.duration(to: .now)
                }
                if text != lastText {
                    if start > 160_000 { updatesAfterRollingWindow += 1 }
                    lastText = text
                }
            }
            let captionTime = try XCTUnwrap(firstCaption)
            XCTAssertLessThan(captionTime, .milliseconds(1_500))
            if resumesCloud {
                await session.publish("Stale cloud result", processed: 0)
                XCTAssertNotEqual(HUD.shared.model.partialText, "Stale cloud result")
                await session.publish("Current cloud result", processed: audio.count / 16)
                XCTAssertEqual(HUD.shared.model.partialText, "Current cloud result")
            }
            let lastCaption = HUD.shared.model.partialText
            if longFixture != nil {
                // A streaming transcript keeps the beginning and appends the end.
                XCTAssertTrue(lastCaption.localizedCaseInsensitiveContains("dokument"))
                XCTAssertGreaterThan(updatesAfterRollingWindow, 5)
                XCTAssertTrue(lastCaption.localizedCaseInsensitiveContains("modrý maják"),
                              "The end of long dictation should already be visible")
            }
            let stopped = ContinuousClock.now
            controller.toggle()
            if resumesCloud {
                await session.publish("Late result after stopping", processed: 0)
                XCTAssertEqual(HUD.shared.model.partialText, lastCaption)
            }
            while delivered == nil, stopped.duration(to: .now) < .seconds(3) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let delivery = stopped.duration(to: .now)
            let text = try XCTUnwrap(delivered)
            if let cloudFinal {
                XCTAssertEqual(text, cloudFinal, "Keep a completed Soniox result even when the preview was local")
            }
            let expected = cloudFinal != nil ? [] : longFixture == nil
                ? ["zítra", "schůzku", "dokument"]
                : ["zítra", "dokument", "modrý maják"]
            for word in expected + (english ? ["project budget"] : []) {
                XCTAssertTrue(text.localizedCaseInsensitiveContains(word), "Missing expected word: \(word)")
            }
            XCTAssertLessThan(delivery, resumesCloud ? .seconds(2) : .seconds(1))
            if mode == "soniox", !finishesCloud, !unavailableStorage {
                let closed = await session.closed
                XCTAssertTrue(closed, "The cloud stream must be canceled on the stop deadline")
            }
            print("[realtime-replay] recording_seconds=\(Double(audio.count) / 16_000) english=\(english) updates_after_10s=\(updatesAfterRollingWindow) engine=\(mode) resumes_cloud=\(resumesCloud) finishes_cloud=\(finishesCloud) switch=\(selectionDuration) first_caption=\(captionTime) stop_to_delivery=\(delivery)")
        }
    }

    func testDelayedQuickTapLeavesRecorderRunningUntilTheSecondPress() async throws {
        let settings = SettingsStore.shared
        let engine = settings.asrEngine
        let pushToTalk = settings.pushToTalk
        let pauseMedia = settings.pauseMediaWhileRecording
        settings.asrEngine = "soniox"
        settings.pushToTalk = true
        settings.pauseMediaWhileRecording = false
        CaptureState.isActive = false

        let microphone = StartupMicrophone()
        let session = SilentCloudSession()
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in session }, loadSonioxKey: { "synthetic" },
            vocabulary: { Vocabulary(persistence: nil) })
        let recording = expectation(description: "microphone started")
        controller.onStateChange = { if $0 == .recording { recording.fulfill() } }
        defer {
            controller.cancel()
            HUD.shared.hide()
            settings.pauseMediaWhileRecording = pauseMedia
            settings.pushToTalk = pushToTalk
            settings.asrEngine = engine
        }

        controller.toggle(at: 100)
        await fulfillment(of: [recording], timeout: 2)
        controller.hotkeyReleased(at: 100.1)
        XCTAssertTrue(HUD.shared.model.hintText.contains(L("Press to insert")))
        XCTAssertEqual(controller.state, .recording)
        XCTAssertTrue(microphone.running)

        controller.toggle(at: 101)
        XCTAssertEqual(controller.state, .transcribing)
        XCTAssertFalse(microphone.running)
    }

    func testLiveSonioxWithSmallCallbacksAndDelayedConnection() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["VOCARET_SYNTHETIC_DICTATION_AUDIO"] else {
            throw XCTSkip("Opt-in billable synthetic Czech dictation")
        }
        let fixture = URL(fileURLWithPath: fixturePath)
        let reader = try MeetingAudioFileReader(url: fixture)
        var audio: [Float] = []
        while let block = try reader.next() { audio += block }
        guard !audio.isEmpty, audio.count <= 16_000 * 8 else {
            XCTFail("Expected at most eight seconds of synthetic speech")
            return
        }
        let bilingual = environment["VOCARET_SYNTHETIC_DICTATION_BILINGUAL"] == "1"
        let settings = SettingsStore.shared
        let engine = settings.asrEngine
        let offline = settings.offlineDictation
        let language = UserDefaults.standard.object(forKey: "dictationLanguage")
        let allowed = UserDefaults.standard.object(forKey: "dictationAutoLanguages")
        let region = settings.sonioxRegion
        let pauseMedia = settings.pauseMediaWhileRecording
        let keepHistory = settings.keepDictationHistory
        let keepModel = settings.keepModelLoaded
        let appDefaults = try XCTUnwrap(UserDefaults(suiteName: "com.jancuhel.vocaret"))
        settings.sonioxRegion = SettingsStore(defaults: appDefaults).sonioxRegion
        settings.asrEngine = "soniox"
        settings.offlineDictation = false
        settings.dictationLanguage = "auto"
        settings.savedDictationAutoLanguages = ["cs", "en"]
        settings.pauseMediaWhileRecording = false
        settings.keepDictationHistory = false
        settings.keepModelLoaded = false
        await Transcriber.shared.unload()
        CaptureState.isActive = false
        let microphone = StartupMicrophone()
        microphone.syntheticFile = fixture
        let delivered = expectation(description: "live synthetic transcript")
        var transcript: String?
        var deliveryTime: ContinuousClock.Instant?
        var liveSession: SonioxTranscriber?
        let vocabulary = Vocabulary(persistence: nil)
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { configuration in
                XCTAssertTrue(configuration.languageHintsStrict)
                XCTAssertEqual(configuration.languageHints, ["cs", "en"])
                let session = SonioxTranscriber(configuration: configuration,
                    transport: NetworkSonioxTransport(), startTimeout: .seconds(5), audioSendTimeout: .seconds(10),
                    endStreamOnFinish: true, finalizationTimeout: .seconds(5))
                liveSession = session
                return session
            },
            loadSonioxKey: {
                try await Task.sleep(for: .milliseconds(1100))
                return try await AsyncAPIKeyAccess.shared.load(.soniox)
            }, vocabulary: { vocabulary })
        controller.transcriptDestination = { { text in
            transcript = text
            deliveryTime = .now
            delivered.fulfill()
        } }
        defer {
            controller.cancel()
            settings.asrEngine = engine
            settings.offlineDictation = offline
            UserDefaults.standard.set(language, forKey: "dictationLanguage")
            UserDefaults.standard.set(allowed, forKey: "dictationAutoLanguages")
            settings.sonioxRegion = region
            settings.pauseMediaWhileRecording = pauseMedia
            settings.keepDictationHistory = keepHistory
            settings.keepModelLoaded = keepModel
            HUD.shared.hide()
        }
        let began = ContinuousClock.now
        controller.toggle()
        while controller.state != .recording, began.duration(to: .now) < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        let listenDelay = began.duration(to: .now)
        let recording = ContinuousClock.now
        var firstCaption: Duration?
        var captions: Set<String> = []
        for offset in stride(from: 0, to: audio.count, by: 160) {
            let end = min(offset + 160, audio.count)
            try await Task.sleep(until: recording.advanced(by: .seconds(Double(end) / 16_000)), clock: .continuous)
            microphone.feed(Array(audio[offset..<end]))
            let caption = HUD.shared.model.partialText
            if !caption.isEmpty {
                if firstCaption == nil { firstCaption = recording.duration(to: .now) }
                captions.insert(caption)
            }
        }
        let stopped = ContinuousClock.now
        controller.toggle()
        await fulfillment(of: [delivered], timeout: 8)
        let end = try XCTUnwrap(deliveryTime)
        let text = try XCTUnwrap(transcript)
        let session = try XCTUnwrap(liveSession)
        let ended = await session.receivedEndOfStream
        if ended {
            let providerText = try await session.finish()
            XCTAssertEqual(text, providerText.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            let coveredText = await session.confirmedTranscript()
            XCTAssertEqual(text, coveredText, "Only fully committed audio can substitute for the terminal frame")
        }
        let captionLatency = try XCTUnwrap(firstCaption)
        XCTAssertGreaterThan(captions.count, 1, "Show evolving captions during capture")
        XCTAssertLessThan(captionLatency, .milliseconds(3_600))
        let delivery = stopped.duration(to: end)
        XCTAssertLessThan(delivery, .milliseconds(5_500))
        XCTAssertFalse(HUD.shared.isPanelVisible)
        let expected = bilingual ? ["zítra", "dokument", "project budget"] : ["zítra", "schůzku", "dokument"]
        for word in expected {
            XCTAssertTrue(text.localizedCaseInsensitiveContains(word), "Missing expected word: \(word)")
        }
        print("[synthetic-dictation] audio_seconds=\(Double(audio.count) / 16_000) bilingual=\(bilingual) listening=\(listenDelay) first_caption=\(captionLatency) captions=\(captions.count) stop_to_delivery=\(delivery) end_ack=\(ended)")
    }

    func testCanStopRecordingBeforeCloudConnectsAndStillDeliverAllAudio() async throws {
        let settings = SettingsStore.shared
        let selection = settings.speechSelection
        let pauseMedia = settings.pauseMediaWhileRecording
        let keepHistory = settings.keepDictationHistory
        settings.keepDictationHistory = false
        settings.speechSelection = .localWithSonioxMeetings
        settings.speechSelection = .soniox
        settings.pauseMediaWhileRecording = false
        CaptureState.isActive = false
        let microphone = StartupMicrophone()
        let session = DelayedStartupSession()
        let delivered = expectation(description: "transcript delivered after delayed cloud startup")
        var transcript: String?
        var audioFormat: String?
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { configuration in
                let payload = try? configuration.data()
                if let payload, let fields = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                    audioFormat = fields["audio_format"] as? String
                }
                return session
            }, loadSonioxKey: { "synthetic" }, localStream: { _, _, _ in
                XCTFail("Explicit Soniox selection must supersede the old offline override")
                return nil
            })
        controller.transcriptDestination = { { text in transcript = text; delivered.fulfill() } }
        defer {
            controller.cancel()
            settings.speechSelection = selection
            settings.pauseMediaWhileRecording = pauseMedia
            settings.keepDictationHistory = keepHistory
            HUD.shared.hide()
        }
        controller.toggle()
        let clock = ContinuousClock.now
        while !(await session.started), clock.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording, "Cloud startup must not block microphone feedback")
        XCTAssertEqual(HUD.shared.model.phase, .recording)
        for _ in 0..<100 { microphone.onSamples?([Float](repeating: 0.1, count: 160)) }
        controller.toggle()
        XCTAssertFalse(microphone.running, "Stop must work while the connection is pending")
        XCTAssertEqual(controller.state, .transcribing)
        await session.open()
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(transcript, "Hello.")
        XCTAssertEqual(audioFormat, "pcm_s16le")
        let samples = await session.totalSamples
        XCTAssertEqual(samples, 16_000, "The first words and final tail must be sent")
    }

    func testInterruptedMicrophoneDuringStartupKeepsItsWarningAfterConnectionFails() async throws {
        let settings = SettingsStore.shared
        let oldEngine = settings.asrEngine
        let oldPause = settings.pauseMediaWhileRecording
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        CaptureState.isActive = false
        let microphone = StartupMicrophone()
        microphone.interruptDuringStart = true
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in RejectedStartupSession() }, loadSonioxKey: { "synthetic" })
        defer {
            controller.cancel()
            settings.asrEngine = oldEngine
            settings.pauseMediaWhileRecording = oldPause
            HUD.shared.hide()
        }
        controller.toggle()
        let began = ContinuousClock.now
        while controller.state != .recording, began.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        XCTAssertEqual(HUD.shared.model.compactStatusText, L("Microphone stopped · Press to insert captured speech"))
    }

    func testConnectionFailureKeepsCapturedSpeechForLocalRecovery() async throws {
        let settings = SettingsStore.shared
        let previousEngine = settings.asrEngine
        let previousPause = settings.pauseMediaWhileRecording
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        CaptureState.isActive = false
        let microphone = StartupMicrophone()
        let session = RejectedStartupSession()
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in session }, loadSonioxKey: { "synthetic-only" })
        defer {
            controller.cancel()
            settings.asrEngine = previousEngine
            settings.pauseMediaWhileRecording = previousPause
            HUD.shared.hide()
        }
        controller.toggle()
        let started = ContinuousClock.now
        while controller.state != .recording, started.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        XCTAssertTrue(microphone.running)
        let url = try XCTUnwrap(microphone.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        while HUD.shared.model.compactStatusText != L("Cloud unavailable · Recording continues locally"), started.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(HUD.shared.model.compactStatusText, L("Cloud unavailable · Recording continues locally"))
        controller.cancel()
        XCTAssertFalse(microphone.running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRecoveryStorageFailureStartsInMemoryWithoutConnectingToSoniox() async throws {
        let settings = SettingsStore.shared
        let oldEngine = settings.asrEngine
        let oldPause = settings.pauseMediaWhileRecording
        let oldLanguage = settings.language
        let oldLanguages = settings.autoLanguages
        let oldOffline = settings.offlineDictation
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        settings.language = "auto"
        settings.autoLanguages = []
        settings.offlineDictation = false
        CaptureState.isActive = false
        let microphone = StartupMicrophone()
        microphone.fileStartError = CocoaError(.fileWriteOutOfSpace)
        var cloudKeyRequested = false
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in RejectedStartupSession() }, loadSonioxKey: {
                cloudKeyRequested = true
                return "synthetic"
            }, localStream: { buffer, _, publish in
                for await _ in buffer.stream {
                    await publish("Local live caption")
                    return "Local live caption"
                }
                return nil
            })
        defer {
            controller.cancel()
            settings.asrEngine = oldEngine
            settings.pauseMediaWhileRecording = oldPause
            settings.language = oldLanguage
            settings.autoLanguages = oldLanguages
            settings.offlineDictation = oldOffline
            HUD.shared.hide()
        }
        controller.toggle()
        let started = ContinuousClock.now
        while controller.state != .recording, started.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        XCTAssertTrue(microphone.running)
        XCTAssertNil(microphone.url)
        microphone.feed([Float](repeating: 0.1, count: LiveAudioChunkBuffer.packetSamples))
        while HUD.shared.model.partialText.isEmpty, started.duration(to: .now) < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(HUD.shared.model.partialText, "Local live caption")
        XCTAssertFalse(cloudKeyRequested)
        XCTAssertEqual(settings.asrEngine, "soniox")
    }

    func testOfflineDictationKeepsTheMeetingEngine() {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        settings.asrEngine = "soniox"
        XCTAssertEqual(settings.dictationEngine, "soniox")
        settings.offlineDictation = true
        XCTAssertEqual(settings.dictationEngine, "nemotron")
        XCTAssertEqual(MeetingProcessingOptions(settings: settings).speechEngine, "soniox")
        settings.asrEngine = "parakeet"
        XCTAssertEqual(settings.dictationEngine, "parakeet")
    }
}

private final class StartupMicrophone: DictationMicrophone {
    var interruptDuringStart = false
    var running = false
    var url: URL?
    var syntheticFile: URL?
    var fileStartError: Error?
    private var captured: [Float] = []
    private var activity = RecordingActivity(sampleRate: 16_000, maximumTailSeconds: 6)
    var level: Float { 0.1 }
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onInterrupted: ((Error?) -> Void)?
    func startInMemory() throws { running = true }
    func startToFile(url: URL) throws {
        if let fileStartError { throw fileStartError }
        self.url = url
        if let syntheticFile {
            try FileManager.default.copyItem(at: syntheticFile, to: url)
        } else {
            try Data([1, 2, 3]).write(to: url)
        }
        running = true
        if interruptDuringStart { onInterrupted?(AudioCaptureError.microphoneUnavailable) }
    }
    func feed(_ samples: [Float]) {
        captured += samples
        activity.append(samples)
        onSamples?(samples)
    }
    func snapshot() -> [Float] { captured }
    func activitySnapshot(tailSeconds: Double) -> RecordingActivitySnapshot {
        captured.isEmpty ? .init(sampleCount: 16_000, sampleRate: 16_000, tail: [0.1], peakEnergy: 0.1)
            : activity.snapshot(tailSeconds: tailSeconds)
    }
    func stop() -> [Float] { running = false; return url == nil ? captured : [] }
}

private actor SilentCloudSession: LiveTranscriptionSession {
    private(set) var closed = false
    private var stopping: CheckedContinuation<String, Never>?
    private var onPartial: (@Sendable (String) async -> Void)?
    private var progress: Int?
    private let finalText: String?
    init(finalText: String? = nil) { self.finalText = finalText }
    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws {
        self.onPartial = onPartial
    }
    func publish(_ text: String, processed: Int) async {
        progress = processed
        await onPartial?(text)
    }
    func processedAudioMilliseconds() async -> Int? { progress }
    func append(_ samples: [Float]) async throws {}
    func finish() async throws -> String {
        if closed { return "" }
        if let finalText {
            try await Task.sleep(for: .milliseconds(70))
            return finalText
        }
        return await withCheckedContinuation { stopping = $0 }
    }
    func detectedLanguage() async -> String? { nil }
    func cancel() async {
        closed = true
        onPartial = nil
        stopping?.resume(returning: "")
        stopping = nil
    }
}

private actor RejectedStartupSession: LiveTranscriptionSession {
    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws {
        throw SonioxTranscriberError.transport("Synthetic offline connection")
    }
    func append(_ samples: [Float]) async throws {}
    func finish() async throws -> String { "" }
    func detectedLanguage() async -> String? { nil }
    func cancel() async {}
}

private actor DelayedStartupSession: LiveTranscriptionSession {
    private(set) var started = false
    private(set) var totalSamples = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws {
        started = true
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
    func append(_ samples: [Float]) async throws { totalSamples += samples.count }
    func finish() async throws -> String { "Hello." }
    func detectedLanguage() async -> String? { "en" }
    func cancel() async { open() }
}
