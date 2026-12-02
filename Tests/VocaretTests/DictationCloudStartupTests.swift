import XCTest
@testable import VocaretCore

@MainActor
final class DictationCloudStartupTests: XCTestCase {
    func testLiveSonioxWithSmallCallbacksAndDelayedConnection() async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["VOCARET_SYNTHETIC_DICTATION_AUDIO"] else {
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
        let settings = SettingsStore.shared
        let engine = settings.asrEngine
        let region = settings.sonioxRegion
        let pauseMedia = settings.pauseMediaWhileRecording
        let keepHistory = settings.keepDictationHistory
        let appDefaults = try XCTUnwrap(UserDefaults(suiteName: "com.jancuhel.vocaret"))
        settings.sonioxRegion = SettingsStore(defaults: appDefaults).sonioxRegion
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        settings.keepDictationHistory = false
        CompanionModel.shared.capturing = false
        let microphone = StartupMicrophone()
        let delivered = expectation(description: "live synthetic Czech transcript")
        var transcript: String?
        var deliveryTime: ContinuousClock.Instant?
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { configuration in
                let syntheticConfiguration = SonioxConfiguration(apiKey: configuration.apiKey,
                    region: configuration.region, languageHints: ["cs", "en"], terms: [], languageHintsStrict: false)
                return SonioxTranscriber(configuration: syntheticConfiguration, startTimeout: .seconds(5))
            },
            loadSonioxKey: {
                try await Task.sleep(for: .milliseconds(1100))
                return try await AsyncAPIKeyAccess.shared.load(.soniox)
            })
        controller.transcriptDestination = { { text in
            transcript = text
            deliveryTime = .now
            delivered.fulfill()
        } }
        defer {
            controller.cancel()
            settings.asrEngine = engine
            settings.sonioxRegion = region
            settings.pauseMediaWhileRecording = pauseMedia
            settings.keepDictationHistory = keepHistory
            HUD.shared.hide(immediately: true)
        }
        let began = ContinuousClock.now
        controller.toggle()
        while controller.state != .recording, began.duration(to: .now) < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        let listenDelay = began.duration(to: .now)
        for offset in stride(from: 0, to: audio.count, by: 160) {
            microphone.onSamples?(Array(audio[offset..<min(offset + 160, audio.count)]))
            try await Task.sleep(for: .milliseconds(10))
        }
        let stopped = ContinuousClock.now
        controller.toggle()
        await fulfillment(of: [delivered], timeout: 8)
        let end = try XCTUnwrap(deliveryTime)
        let text = try XCTUnwrap(transcript)
        for word in ["zítra", "schůzku", "dokument"] {
            XCTAssertTrue(text.localizedCaseInsensitiveContains(word), "Missing expected word: \(word)")
        }
        print("[synthetic-dictation] audio_seconds=\(Double(audio.count) / 16_000) listening=\(listenDelay) stop_to_delivery=\(stopped.duration(to: end))")
    }

    func testCanStopRecordingBeforeCloudConnectsAndStillDeliverAllAudio() async throws {
        let settings = SettingsStore.shared
        let engine = settings.asrEngine
        let pauseMedia = settings.pauseMediaWhileRecording
        let keepHistory = settings.keepDictationHistory
        settings.keepDictationHistory = false
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        CompanionModel.shared.capturing = false
        let microphone = StartupMicrophone()
        let session = DelayedStartupSession()
        let delivered = expectation(description: "transcript delivered after delayed cloud startup")
        var transcript: String?
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in session }, loadSonioxKey: { "synthetic" })
        controller.transcriptDestination = { { text in transcript = text; delivered.fulfill() } }
        defer {
            controller.cancel()
            settings.asrEngine = engine
            settings.pauseMediaWhileRecording = pauseMedia
            settings.keepDictationHistory = keepHistory
            HUD.shared.hide(immediately: true)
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
        let samples = await session.totalSamples
        XCTAssertEqual(samples, 16_000, "The first words and final tail must be sent")
    }

    func testInterruptedMicrophoneDuringStartupKeepsItsWarningAfterConnectionFails() async throws {
        let settings = SettingsStore.shared
        let oldEngine = settings.asrEngine
        let oldPause = settings.pauseMediaWhileRecording
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        CompanionModel.shared.capturing = false
        let microphone = StartupMicrophone()
        microphone.interruptDuringStart = true
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in RejectedStartupSession() }, loadSonioxKey: { "synthetic" })
        defer {
            controller.cancel()
            settings.asrEngine = oldEngine
            settings.pauseMediaWhileRecording = oldPause
            HUD.shared.hide(immediately: true)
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
        CompanionModel.shared.capturing = false
        let microphone = StartupMicrophone()
        let session = RejectedStartupSession()
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in session }, loadSonioxKey: { "synthetic-only" })
        defer {
            controller.cancel()
            settings.asrEngine = previousEngine
            settings.pauseMediaWhileRecording = previousPause
            HUD.shared.hide(immediately: true)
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
}

private final class StartupMicrophone: DictationMicrophone {
    var interruptDuringStart = false
    var running = false
    var url: URL?
    var level: Float { 0.1 }
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onInterrupted: ((Error?) -> Void)?
    func startInMemory() throws { running = true }
    func startToFile(url: URL) throws {
        self.url = url
        try Data([1, 2, 3]).write(to: url)
        running = true
        if interruptDuringStart { onInterrupted?(AudioCaptureError.microphoneUnavailable) }
    }
    func snapshot() -> [Float] { [] }
    func activitySnapshot(tailSeconds: Double) -> RecordingActivitySnapshot {
        .init(sampleCount: 16_000, sampleRate: 16_000, tail: [0.1], peakEnergy: 0.1)
    }
    func stop() -> [Float] { running = false; return [] }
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
    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws {
        started = true
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { continuation?.resume(); continuation = nil }
    func append(_ samples: [Float]) async throws { totalSamples += samples.count }
    func finish() async throws -> String { "Hello." }
    func detectedLanguage() async -> String? { "en" }
    func cancel() async { open() }
}
