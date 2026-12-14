import AppKit
import Carbon.HIToolbox
import FluidAudio

private enum LiveDictationConfigurationError: Error, LocalizedError {
    case missingSonioxKey

    var errorDescription: String? {
        switch self {
        case .missingSonioxKey:
            return "Add your Soniox API key in Settings before selecting live transcription."
        }
    }
}

private struct LiveAudioFeedError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

/// Freeze the hold duration at the first release so startup latency and a
/// duplicate release cannot turn a quick toggle tap into push-to-talk.
struct DictationGestureState {
    private var pressStarted: TimeInterval?
    private var releasedDuration: TimeInterval?

    var isHeld: Bool { pressStarted != nil }
    var wasReleased: Bool { releasedDuration != nil }

    mutating func begin(at time: TimeInterval) {
        pressStarted = time
        releasedDuration = nil
    }

    mutating func release(at time: TimeInterval) {
        guard let pressStarted, time >= pressStarted else { return }
        releasedDuration = time - pressStarted
        self.pressStarted = nil
    }

    func heldDuration(at time: TimeInterval) -> TimeInterval {
        releasedDuration ?? pressStarted.map { max(0, time - $0) } ?? 0
    }
}

/// Hotkey → record → transcribe → (optionally clean) → paste at caret.
@MainActor
public final class DictationController {
    typealias LocalStream = (LiveAudioChunkBuffer, NemotronUnifiedLanguage,
        @escaping @Sendable (String) async -> Void) async throws -> String?

    public enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    public private(set) var state: State = .idle {
        didSet { CaptureState.isActive = state != .idle; onStateChange?(state) }
    }

    public var transcriptDestination: (() -> ((String) -> Void)?)?
    private var recordingDestination: ((String) -> Void)?
    private var draftCleanup: Task<Void, Never>?
    private var liveInsertion: LiveTextInsertion?
    private var recordingTarget: Task<TextInsertionTarget?, Never>?
    public var onStateChange: ((State) -> Void)?

    private let recorder: any DictationMicrophone
    /// Guards the async gap in start() (permission prompt) against a second
    /// hotkey press starting a second recording.
    private var isStarting = false
    private var startupTask: Task<Void, Never>?
    private var startupGeneration = 0
    private let requestMicrophone: @MainActor () async -> Bool
    /// The transcribe/clean/paste job, kept so Esc can abort a slow cleanup.
    private var job: Task<Void, Never>?
    private var jobGeneration = 0
    private var activeJobGeneration: Int?

    /// A transcription started while the user was still holding the hotkey,
    /// during a pause in speech. `sampleCount` is how much audio it covers, so
    /// finish() can check that nothing was said afterwards before trusting it.
    private var speculative: (sampleCount: Int, coversRecording: Bool, task: Task<String, Error>)?
    private var previewInProgress = false
    private var captureStarted = ContinuousClock.now
    private var cloudPartialAt = ContinuousClock.now
    private var showsLocalPreview = false
    private var speechWatcher: Task<Void, Never>?
    private var liveAudioBuffer: LiveAudioChunkBuffer?
    private var liveAudioTask: Task<LiveTranscript, Error>?
    /// Ownership moves here after recording stops so Esc can still close a
    /// stalled, potentially billable cloud stream while finalization is active.
    private var finishingLiveAudioTask: Task<LiveTranscript, Error>?
    private var finishingLiveOwner: Int?
    private var recordingNotice: String?
    private var recordingEngine = "nemotron"
    private var recoveryRecording: DictationRecoveryRecording?
    private var finishingRecoveryRecording: DictationRecoveryRecording?
    private let makeLiveSession: ((SonioxConfiguration) -> any LiveTranscriptionSession)?
    private let loadSonioxKey: () async throws -> String?
    private let localStream: LocalStream?
    private let vocabulary: () -> Vocabulary


    public init() {
        recorder = MicRecorder(activityTailSeconds: 6)
        requestMicrophone = { await Permissions.requestMicrophone() }
        makeLiveSession = nil
        loadSonioxKey = { try await AsyncAPIKeyAccess.shared.load(.soniox) }
        localStream = nil
        vocabulary = { .shared }
    }

    init(requestMicrophone: @escaping @MainActor () async -> Bool,
         recorder: any DictationMicrophone = MicRecorder(),
         makeLiveSession: @escaping (SonioxConfiguration) -> any LiveTranscriptionSession = { SonioxTranscriber(configuration: $0) },
         loadSonioxKey: @escaping () async throws -> String? = { try await AsyncAPIKeyAccess.shared.load(.soniox) },
         vocabulary: @escaping () -> Vocabulary = { .shared },
         localStream: LocalStream? = nil) {
        self.requestMicrophone = requestMicrophone
        self.recorder = recorder
        self.makeLiveSession = makeLiveSession
        self.loadSonioxKey = loadSonioxKey
        self.localStream = localStream
        self.vocabulary = vocabulary
    }

    /// Shorter than this and the press counts as a tap (toggle mode) rather
    /// than a hold, so a quick tap-speak-tap still works.
    private static let holdThreshold: TimeInterval = 0.35
    private var gesture = DictationGestureState()

    public func toggle() {
        toggle(at: nil)
    }

    /// Hotkey went down.
    func toggle(at time: TimeInterval?) {
        switch state {
        case .idle:
            guard !isStarting, !CaptureState.isActive else { return }
            CaptureState.isActive = true
            gesture = DictationGestureState()
            if let time { gesture.begin(at: time) }
            start()
        case .recording:
            gesture = DictationGestureState()
            finish(trigger: .press)
        case .transcribing:
            break // ignore presses while a transcription is in flight; Esc cancels
        }
    }

    /// Hotkey came back up. In push-to-talk mode a held key ends the recording
    /// and inserts immediately; a quick tap leaves it recording until the next
    /// press.
    public func hotkeyReleased() {
        hotkeyReleased(at: GetCurrentEventTime())
    }

    func hotkeyReleased(at time: TimeInterval) {
        guard SettingsStore.shared.pushToTalk, gesture.isHeld else { return }
        gesture.release(at: time)
        // Released before the mic finished starting (permission check, engine
        // start): remember it so start() can honour it instead of recording on.
        if isStarting {
            return
        }
        guard state == .recording, gesture.wasReleased else { return }
        guard gesture.heldDuration(at: time) >= Self.holdThreshold else {
            HUD.shared.model.hintText = recordingHint(holding: false)
            return
        }
        gesture = DictationGestureState()
        finish(trigger: .release)
    }

    public func cancel() {
        if let cleanup = liveInsertion?.cancel() { draftCleanup = cleanup }
        liveInsertion = nil
        recordingTarget?.cancel()
        recordingTarget = nil
        if isStarting {
            startupGeneration &+= 1
            startupTask?.cancel()
            startupTask = nil
            isStarting = false
            gesture = DictationGestureState()
            cancelLiveCapture()
            _ = recorder.stop()
            recoveryRecording?.remove()
            recoveryRecording = nil
            MediaPauser.shared.resumeIfPaused()
            unregisterCancelHotkey()
            CaptureState.isActive = false
            HUD.shared.hide()
            return
        }
        switch state {
        case .recording:
            cancelSpeculation()
            cancelLiveCapture()
            _ = recorder.stop()
            recoveryRecording?.remove()
            recoveryRecording = nil
            MediaPauser.shared.resumeIfPaused()
            unregisterCancelHotkey()
            SoundPlayer.play(.stop)
            HUD.shared.hide()
            state = .idle
        case .transcribing:
            let cancelledGeneration = activeJobGeneration
            job?.cancel()
            finishingRecoveryRecording?.remove()
            finishingRecoveryRecording = nil
            if let cancelledGeneration {
                cancelFinishingLiveCapture(ownedBy: cancelledGeneration)
                if DictationJobOwnership.isCurrent(
                    cancelledGeneration,
                    activeGeneration: activeJobGeneration
                ) {
                    activeJobGeneration = nil
                    job = nil
                }
            }
            unregisterCancelHotkey()
            HUD.shared.hide()
            state = .idle
        case .idle:
            break
        }
    }

    /// Called on app quit while recording: stop the engine cleanly.
    public func stopForTermination() {
        cancel()
        recoveryRecording?.remove()
        recoveryRecording = nil
        finishingRecoveryRecording?.remove()
        finishingRecoveryRecording = nil
        MediaPauser.shared.resumeIfPausedNow()
    }

    private func start() {
        recordingDestination = transcriptDestination?()
        recordingTarget?.cancel()
        liveInsertion = nil
        recordingTarget = recordingDestination == nil ? TextInserter.captureTargetWhenReady(after: draftCleanup) : nil
        draftCleanup = nil
        recordingNotice = nil
        isStarting = true
        startupGeneration &+= 1
        let owner = startupGeneration
        if SettingsStore.shared.liveInsertion, let recordingTarget {
            Task { [weak self] in
                guard let target = await recordingTarget.value, let self,
                      self.startupGeneration == owner, self.isStarting || self.state == .recording,
                      let field = TextInserter.liveField(for: target) else { return }
                self.liveInsertion = LiveTextInsertion(field: field)
            }
        }
        HUD.shared.beginDictation(status: L("Preparing microphone…"), hint: L("Esc cancels"))
        registerCancelHotkey()
        startupTask = Task { @MainActor in
            defer {
                if startupGeneration == owner {
                    isStarting = false
                    startupTask = nil
                    if state == .idle {
                        recordingTarget?.cancel()
                        recordingTarget = nil
                        liveInsertion = nil
                        CaptureState.isActive = false
                        unregisterCancelHotkey()
                    }
                }
            }
            let permitted = await requestMicrophone()
            guard startupGeneration == owner, !Task.isCancelled else { return }
            guard permitted else {
                HUD.shared.flash("Microphone access denied — enable it in System Settings")
                Permissions.openMicrophoneSettings()
                return
            }
            guard state == .idle else { return }
            recordingEngine = SettingsStore.shared.dictationEngine
            guard recordingEngine == "soniox" || Transcriber.configuredDecoder(for: recordingEngine, dictation: true) != nil else {
                HUD.shared.flash(TranscriberError.unsupportedLanguage.localizedDescription, seconds: 5)
                return
            }
            captureStarted = .now
            cloudPartialAt = captureStarted
            showsLocalPreview = false
            recorder.onInterrupted = { [weak self] error in
                guard let self, self.startupGeneration == owner else { return }
                self.handleInterruption(error)
            }
            MediaPauser.shared.pauseIfPlaying()
            let captureStart = ContinuousClock.now
            do {
                try startCapture(owner: owner)
            } catch {
                guard startupGeneration == owner, !Task.isCancelled else { return }
                cancelLiveCapture()
                _ = recorder.stop()
                recoveryRecording = nil
                MediaPauser.shared.resumeIfPaused()
                SoundPlayer.play(.error)
                let details = error as NSError
                Log.error("Dictation capture start failed (\(details.domain):\(details.code))")
                HUD.shared.flash("Could not start recording: \(error.localizedDescription)")
                return
            }
            Log.info("Dictation microphone ready in \(captureStart.duration(to: .now))")
            SoundPlayer.play(.start)
            state = .recording
            if recordingEngine == "soniox" || liveAudioTask == nil { startSpeechWatcher() }
            let heldDuration = gesture.heldDuration(at: GetCurrentEventTime())
            let holding = SettingsStore.shared.pushToTalk && gesture.isHeld
            HUD.shared.beginRecording(
                status: recordingNotice ?? (recordingEngine == "soniox" ? L("Live · Soniox") : L("Local transcription")),
                hint: recordingHint(holding: holding),
                level: { [weak recorder] in recorder?.level ?? 0 }
            )
            registerCancelHotkey()

            // The key was already let go while we were starting up.
            if gesture.wasReleased, SettingsStore.shared.pushToTalk, heldDuration >= Self.holdThreshold {
                gesture = DictationGestureState()
                finish(trigger: .releaseDuringStartup)
            }
        }
    }

    private func startCapture(owner: Int) throws {
        if recordingEngine == "soniox" {
            do {
                try startCloudCapture(owner: owner)
                return
            } catch {
                let fallback = Transcriber.localRecoveryEngine
                guard Self.isRecordingStorageError(error), Transcriber.configuredDecoder(for: fallback, dictation: true) != nil else {
                    throw error
                }
                cancelLiveCapture()
                recordingEngine = fallback
                Log.warn("Temporary dictation audio unavailable; starting local capture in memory")
            }
        }

        let settings = SettingsStore.shared
        let language = recordingEngine == "nemotron"
            ? NemotronEngine.language(selected: settings.dictationLanguage, allowed: settings.dictationAutoLanguages) : nil
        // A cold Core ML compilation can exceed a minute. Allow up to two
        // minutes of pending packets without falling back to another model.
        let buffer = language.map { _ in LiveAudioChunkBuffer(capacity: 1_200) }
        liveAudioBuffer = buffer
        if let buffer { recorder.onSamples = { buffer.yield($0) } }
        try recorder.startInMemory()
        if let language, let buffer {
            liveAudioTask = Task { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.streamLocalDictation(owner: owner, language: language, buffer: buffer)
            }
        }
    }

    private func startCloudCapture(owner: Int) throws {
        let recording: DictationRecoveryRecording
        do { recording = try DictationRecoveryRecording() }
        catch { throw AudioCaptureError.recordingStorageUnavailable(error) }
        let buffer = LiveAudioChunkBuffer(capacity: 120)
        liveAudioBuffer = buffer
        recorder.onSamples = { buffer.yield($0) }
        try recorder.startToFile(url: recording.url)
        recoveryRecording = recording
        liveAudioTask = Task { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.streamDictation(owner: owner, buffer: buffer)
        }
    }

    private static func isRecordingStorageError(_ error: Error) -> Bool {
        if let captureError = error as? AudioCaptureError, case .recordingStorageUnavailable = captureError { return true }
        let fileError = error as NSError
        return fileError.domain == NSCocoaErrorDomain
            && (CocoaError.fileWriteUnknown.rawValue...CocoaError.fileWriteVolumeReadOnly.rawValue).contains(fileError.code)
    }

    private func recordingHint(holding: Bool) -> String {
        let action = holding ? L("Release to insert") : L("Press to insert")
        return "\(action) · \(SettingsStore.shared.dictationHotkeyLabel) · \(L("Esc cancels"))"
    }

    private func handleInterruption(_ error: Error?) {
        guard state == .recording || isStarting else { return }
        Log.warn("Dictation recording interrupted: \(error?.localizedDescription ?? "audio device changed")")
        // Keep what we have; the user can stop normally. Just tell them.
        let notice = error == nil ? L("Audio device changed — press the hotkey to insert")
            : L("Microphone stopped · Press to insert captured speech")
        recordingNotice = notice
        HUD.shared.update(notice)
    }

    private struct LiveTranscript: Sendable {
        let text: String
        let language: String?
    }

    private func streamDictation(owner: Int, buffer: LiveAudioChunkBuffer) async throws -> LiveTranscript {
        do {
            guard let apiKey = try await loadSonioxKey() else {
                throw LiveDictationConfigurationError.missingSonioxKey
            }
            try Task.checkCancellation()
            let settings = SettingsStore.shared
            let hints = SonioxConfiguration.dictationLanguageHints(
                selected: settings.dictationLanguage, savedAutomatic: settings.savedDictationAutoLanguages
            )
            let configuration = SonioxConfiguration(
                apiKey: apiKey,
                region: SonioxRegion(rawValue: settings.sonioxRegion) ?? .eu,
                languageHints: hints.codes,
                terms: Self.sonioxTerms(from: vocabulary().terms),
                languageHintsStrict: hints.strict,
                audioFormat: .signed16
            )
            let session: any LiveTranscriptionSession
            if let makeLiveSession { session = makeLiveSession(configuration) }
            else {
                let backupReady = await Transcriber.shared.cloudFallbackIsReady()
                session = SonioxTranscriber(configuration: configuration, transport: NetworkSonioxTransport(),
                    startTimeout: .seconds(5), audioSendTimeout: backupReady ? .seconds(2) : .seconds(10),
                    endStreamOnFinish: false, finalizationTimeout: backupReady ? .milliseconds(900) : .seconds(5))
            }
            return try await withTaskCancellationHandler {
                do {
                    let connectionStart = ContinuousClock.now
                    try await session.start { [weak self, weak session] partial in
                        let processed = await session?.processedAudioMilliseconds()
                        await MainActor.run { [weak self] in
                            guard let self, self.startupGeneration == owner,
                                  self.state == .recording else { return }
                            if self.showsLocalPreview {
                                let activity = self.recorder.activitySnapshot(tailSeconds: 0)
                                let captured = Int(Double(activity.sampleCount) / activity.sampleRate * 1_000)
                                guard let processed, captured - processed <= 400 else { return }
                                self.showsLocalPreview = false
                            }
                            self.cloudPartialAt = .now
                            self.publishCaption(partial, source: "Soniox")
                            self.liveInsertion?.preview(partial)
                        }
                    }
                    Log.info("Soniox dictation connection ready in \(connectionStart.duration(to: .now))")
                    for await packet in buffer.stream {
                        try Task.checkCancellation()
                        try Self.checkLiveAudioBuffer(buffer)
                        try await session.append(packet)
                    }
                    try Task.checkCancellation()
                    try Self.checkLiveAudioBuffer(buffer)
                    let text: String
                    do {
                        text = try await session.finish()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try Task.checkCancellation()
                        guard let confirmed = await session.confirmedTranscript() else { throw error }
                        try Task.checkCancellation()
                        text = confirmed
                    }
                    return LiveTranscript(text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                        language: await session.detectedLanguage())
                } catch {
                    await session.cancel()
                    throw error
                }
            } onCancel: {
                Task { await session.cancel() }
            }
        } catch {
            buffer.finish()
            if !Task.isCancelled, state == .recording, liveAudioBuffer === buffer {
                recorder.onSamples = nil
                if recordingNotice == nil {
                    HUD.shared.update(L("Cloud unavailable · Recording continues locally"))
                }
            }
            throw error
        }
    }

    private func streamLocalDictation(
        owner: Int, language: NemotronUnifiedLanguage, buffer: LiveAudioChunkBuffer
    ) async throws -> LiveTranscript {
        let warming = await !NemotronEngine.shared.streamingIsReady(language: language)
        if warming, startupGeneration == owner, state == .recording, recordingNotice == nil {
            HUD.shared.update(L("Loading local speech model…"))
        }
        do {
            let onPartial: @Sendable (String) async -> Void = { [weak self] partial in
                await MainActor.run { [weak self] in
                    guard let self, self.startupGeneration == owner, self.state == .recording,
                          self.liveAudioBuffer === buffer else { return }
                    if warming, self.recordingNotice == nil, HUD.shared.model.partialText.isEmpty {
                        HUD.shared.update(L("Local transcription"))
                    }
                    self.publishCaption(partial, source: "Nemotron streaming")
                    self.liveInsertion?.preview(partial)
                }
            }
            let text: String?
            if let localStream { text = try await localStream(buffer, language, onPartial) }
            else { text = try await Transcriber.shared.streamLocalDictation(buffer, language: language, partial: onPartial) }
            if let text {
                return LiveTranscript(text: text, language: language == .auto ? nil : language.rawValue)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.warn("Nemotron streaming failed: \(error.localizedDescription)")
        }

        try Task.checkCancellation()
        buffer.finish()
        if startupGeneration == owner, state == .recording, liveAudioBuffer === buffer {
            recorder.onSamples = nil
            liveAudioBuffer = nil
            startSpeechWatcher()
        }
        return LiveTranscript(text: "", language: nil)
    }

    private static func checkLiveAudioBuffer(_ buffer: LiveAudioChunkBuffer) throws {
        if buffer.hasOverflowed {
            throw LiveAudioFeedError(message: "Soniox audio buffering overflowed while the connection was stalled.")
        }
    }

    private func cancelLiveCapture() {
        recorder.onSamples = nil
        liveAudioBuffer?.finish()
        liveAudioBuffer = nil
        liveAudioTask?.cancel()
        liveAudioTask = nil
    }

    private func cancelFinishingLiveCapture(ownedBy owner: Int? = nil) {
        if let owner, finishingLiveOwner != owner { return }
        finishingLiveAudioTask?.cancel()
        finishingLiveAudioTask = nil
        finishingLiveOwner = nil
    }

    /// Soniox accepts up to 10,000 context characters. Leave margin for JSON
    /// and future context fields while keeping user vocabulary order stable.
    static func sonioxTerms(from terms: [String]) -> [String] {
        var result: [String] = []
        var bytes = 0
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let nextBytes = trimmed.utf8.count + 1
            guard bytes + nextBytes <= 8_000 else { break }
            result.append(trimmed)
            bytes += nextBytes
        }
        return result
    }

    /// Preview in short windows and leave the authoritative full recording
    /// intact. In cloud mode, use local captions only if Soniox falls behind.
    private func startSpeechWatcher() {
        let engine = recordingEngine
        let settings = SettingsStore.shared
        let continuous = engine == "soniox" || (engine == "nemotron"
            && NemotronEngine.language(selected: settings.dictationLanguage, allowed: settings.dictationAutoLanguages) != nil)
        speechWatcher?.cancel()
        speechWatcher = Task { [weak self] in
            // No need to poll microphone activity for a cold cloud backup.
            if engine == "soniox", await !Transcriber.shared.cloudFallbackIsReady() { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, !Task.isCancelled else { return }
                await self.updateLocalPreview(engine: engine, continuous: continuous)
            }
        }
    }

    private func updateLocalPreview(engine: String, continuous: Bool) async {
        guard state == .recording, !previewInProgress else { return }
        let cloud = engine == "soniox"
        if cloud, !showsLocalPreview, cloudPartialAt.duration(to: .now) < .milliseconds(700) { return }

        let activity = recorder.activitySnapshot()
        let previousCount = speculative?.sampleCount ?? 0
        let paused = !cloud && SpeechPause.shouldSpeculate(on: activity, alreadySpeculatedCount: previousCount)
        guard paused || (continuous && SpeechPause.shouldPreview(on: activity, after: previousCount)) else { return }
        let owner = startupGeneration
        if cloud {
            guard await Transcriber.shared.cloudFallbackIsReady(), !Task.isCancelled,
                  state == .recording, startupGeneration == owner,
                  showsLocalPreview || cloudPartialAt.duration(to: .now) >= .milliseconds(700) else { return }
        }

        let count: Int
        let samples: [Float]
        if cloud {
            let recent = recorder.activitySnapshot(tailSeconds: 6)
            count = recent.sampleCount
            samples = recent.tail
        } else {
            let snapshot = recorder.snapshot()
            count = snapshot.count
            let limit = Int(activity.sampleRate * 10)
            samples = continuous && count > limit ? Array(snapshot.suffix(limit)) : snapshot
        }

        let decodeEngine = cloud ? "nemotron" : engine
        let task = Task.detached(priority: .userInitiated) {
            let text = try await Transcriber.shared.transcribe(samples: samples, engine: decodeEngine)
            try Task.checkCancellation()
            return text
        }
        previewInProgress = true
        speculative = (count, paused && samples.count == count, task)
        Task { [weak self] in
            let text = try? await task.value
            guard let self, self.startupGeneration == owner, self.state == .recording,
                  self.speculative?.sampleCount == count else { return }
            self.previewInProgress = false
            guard let text, !text.isEmpty else { return }
            if cloud {
                guard self.showsLocalPreview || self.cloudPartialAt.duration(to: .now) >= .milliseconds(700) else { return }
                self.showsLocalPreview = true
            }
            self.publishCaption(text, source: decodeEngine)
        }
    }

    private func publishCaption(_ text: String, source: String) {
        if HUD.shared.model.partialText.isEmpty, !text.isEmpty {
            Log.info("First dictation caption from \(source) in \(captureStarted.duration(to: .now))")
        }
        HUD.shared.updatePartial(text)
    }

    private func cancelSpeculation() {
        speechWatcher?.cancel()
        speechWatcher = nil
        speculative?.task.cancel()
        speculative = nil
        previewInProgress = false
    }

    /// The speculative result is only usable if the audio recorded after it was
    /// silence — otherwise the user said something it never heard.
    private func usableSpeculation(finalSamples: [Float]) -> Task<String, Error>? {
        guard let speculative, speculative.coversRecording else { return nil }
        guard SpeechPause.covers(speculative.sampleCount, of: finalSamples) else {
            Log.info("Speech continued after the pause — transcribing the whole clip")
            return nil
        }
        return speculative.task
    }

    private enum StopTrigger: String {
        case press = "a second press"
        case release = "trigger key release"
        case releaseDuringStartup = "trigger key release during microphone startup"
    }

    private func finish(trigger: StopTrigger) {
        let insertion = liveInsertion
        insertion?.stopPreviews()
        let destination = recordingDestination
        let target = recordingTarget
        recordingTarget = nil
        speechWatcher?.cancel()
        speechWatcher = nil
        let activity = recorder.activitySnapshot()
        let samples = recorder.stop()
        let recovery = recoveryRecording
        recoveryRecording = nil
        recorder.onSamples = nil
        let headStart = usableSpeculation(finalSamples: samples)
        if headStart == nil { speculative?.task.cancel() }
        speculative = nil
        previewInProgress = false

        // Flush the last packet; the cloud task drains the buffered audio and
        // finalizes even when the user stops before the connection is ready.
        liveAudioBuffer?.finish()
        liveAudioBuffer = nil
        let audioTaskBeingFinalized = liveAudioTask
        let localPreviewWasActive = showsLocalPreview
        liveAudioTask = nil
        finishingLiveAudioTask = audioTaskBeingFinalized

        MediaPauser.shared.resumeIfPaused()
        let recordingSeconds = Double(activity.sampleCount) / MicRecorder.transcriptionSampleRate
        Log.info("Dictation stopped by \(trigger.rawValue) after \(recordingSeconds) seconds of captured audio")
        let transcriptionStarted = Date()
        let stoppedAt = ContinuousClock.now
        let engine = recordingEngine
        SoundPlayer.play(.stop)
        state = .transcribing
        HUD.shared.beginTranscribing(
            status: engine == "soniox" ? L("Finalizing…") : L("Transcribing locally…"),
            hint: L("Esc cancels")
        )
        startTranscriptionJob(recovery: recovery) { [self] thisJobGeneration in
            defer {
                if let cleanup = insertion?.cancel() { draftCleanup = cleanup }
                if liveInsertion === insertion { liveInsertion = nil }
            }
            do {
                let hasLocalSpeech = recovery != nil
                    ? activity.peakEnergy > UtteranceChunker().absoluteThreshold
                    : !UtteranceChunker().chunks(in: samples).isEmpty
                var cloudText: String?
                var cloudLanguage: String?
                var cloudFailure: String?
                var localStreamResult: LiveTranscript?
                var cloudRecovery: Task<(text: String, language: String?, model: String), Error>?
                defer { cloudRecovery?.cancel() }
                if let audioTaskBeingFinalized, engine == "nemotron" {
                    if hasLocalSpeech {
                        localStreamResult = try await audioTaskBeingFinalized.value
                    } else {
                        audioTaskBeingFinalized.cancel()
                    }
                } else if let audioTaskBeingFinalized {
                    let fallbackReady = await Transcriber.shared.cloudFallbackIsReady()
                    if fallbackReady && localPreviewWasActive && hasLocalSpeech {
                        // A local preview can appear while the cloud is still
                        // catching up. Recover in parallel during the short
                        // grace period for a fully finalized cloud result.
                        cloudRecovery = Task { try await Self.recoverCloudDictation(recovery, samples: samples) }
                    }
                    let stopBudget: Duration = .milliseconds(localPreviewWasActive ? 250 : 1_200)
                    let deadline = fallbackReady ? Task {
                        do { try await Task.sleep(for: stopBudget) } catch { return }
                        audioTaskBeingFinalized.cancel()
                    } : nil
                    defer { deadline?.cancel() }
                    do {
                        let result = try await audioTaskBeingFinalized.value
                        cloudText = result.text
                        cloudLanguage = result.language
                        if result.text.isEmpty { cloudFailure = "No text returned" }
                        else { cloudRecovery?.cancel() }
                    } catch {
                        try Task.checkCancellation()
                        if audioTaskBeingFinalized.isCancelled {
                            cloudFailure = "Soniox stop deadline exceeded"
                        } else {
                            cloudFailure = Self.cloudFailureSummary(error)
                        }
                    }
                }
                try Task.checkCancellation()

                let cloudResult = LiveDictationPolicy.cloudResult(
                    engine: engine,
                    transcript: cloudText
                )
                let nextStep = LiveDictationPolicy.nextStep(
                    engine: engine,
                    cloudResult: cloudResult,
                    hasLocalSpeech: hasLocalSpeech
                )

                var text: String
                var modelLabel: String
                var transcriptLanguage: String?
                switch nextStep {
                case .useCloudTranscript:
                    text = cloudText ?? ""
                    modelLabel = "Soniox \(SonioxConfiguration.model)"
                    transcriptLanguage = SettingsStore.shared.dictationLanguage == "auto"
                        ? cloudLanguage
                        : SettingsStore.shared.dictationLanguage
                case .transcribeLocally:
                    if let cloudFailure {
                        Log.warn("Soniox unavailable; using retained local audio (\(cloudFailure))")
                        HUD.shared.update(L("Cloud unavailable · Local fallback"))
                    }
                    if engine == "soniox" {
                        let fallback: (text: String, language: String?, model: String)
                        if let cloudRecovery {
                            fallback = try await withTaskCancellationHandler {
                                try await cloudRecovery.value
                            } onCancel: {
                                cloudRecovery.cancel()
                            }
                        } else {
                            fallback = try await Self.recoverCloudDictation(recovery, samples: samples)
                        }
                        text = fallback.text
                        transcriptLanguage = fallback.language
                        modelLabel = fallback.model
                    } else if let localStreamResult, !localStreamResult.text.isEmpty {
                        text = localStreamResult.text
                        transcriptLanguage = localStreamResult.language
                        modelLabel = NemotronEngine.modelLabel
                    } else if let headStart {
                        text = try await headStart.value
                        transcriptLanguage = await Transcriber.shared.lastLanguage
                        modelLabel = Self.localModelLabel(for: engine)
                    } else {
                        text = try await Transcriber.shared.transcribe(samples: samples, engine: engine)
                        transcriptLanguage = await Transcriber.shared.lastLanguage
                        modelLabel = Self.localModelLabel(for: engine)
                    }
                case .noTranscript:
                    text = ""
                    modelLabel = engine == "soniox" ? "Soniox \(SonioxConfiguration.model)" : Self.localModelLabel(for: engine)
                    transcriptLanguage = nil
                }

                try Task.checkCancellation()
                if text.isEmpty {
                    HUD.shared.flash("Nothing recognized")
                    return
                }
                let recognizedAt = ContinuousClock.now
                let finalized = try await DictationFinalizer.finalize(
                    rawText: text,
                    recordingSeconds: recordingSeconds,
                    transcriptionStarted: transcriptionStarted,
                    model: modelLabel,
                    cleanup: nil,
                    learnCorrections: { vocabulary().learn(from: $0, to: $1) },
                    correct: {
                        TranscriptCorrector.apply($0, vocabulary: vocabulary(), language: transcriptLanguage)
                    }
                )
                let correctedAt = ContinuousClock.now
                let outcome = try await DictationFinalizer.deliver(
                    finalized,
                    history: .shared,
                    present: { HUD.shared.updatePartial($0) },
                    insert: {
                        if let destination {
                            destination($0)
                            return nil
                        }
                        if let result = await insertion?.finish($0) { return result }
                        return await TextInserter.insert($0, into: target?.value)
                    }
                )
                try Task.checkCancellation()
                Log.info("Dictation delivered in \(stoppedAt.duration(to: .now)) after stop")
                Log.info("Dictation stages recognition=\(stoppedAt.duration(to: recognizedAt)) correction=\(recognizedAt.duration(to: correctedAt)) delivery=\(correctedAt.duration(to: .now))")
                switch outcome {
                case .noAccessibility:
                    HUD.shared.flash(L("Accessibility required · Copied to clipboard"), seconds: 4)
                case .targetChanged:
                    HUD.shared.flash(L("Focus changed · Copied to clipboard"), seconds: 3)
                case .pasteUnconfirmed:
                    HUD.shared.flash(L("Paste unconfirmed · Use Copy Last"), seconds: 4)
                case .modifiersHeld:
                    HUD.shared.flash(L("Copied to clipboard"), seconds: 1.2)
                case .cancelled, .insertedViaAccessibility, .pastedViaClipboard, nil:
                    HUD.shared.hide()
                }
            } catch is CancellationError {
                // cancel() already updated the HUD/state.
            } catch {
                guard activeJobGeneration == thisJobGeneration, !Task.isCancelled else { return }
                SoundPlayer.play(.error)
                HUD.shared.flash("Transcription failed: \(error.localizedDescription)", seconds: 4)
                Log.error("Dictation failed: \(error)")
            }
        }
    }

    /// Own cleanup outside the provider's async operation so quit and cancel
    /// can delete private audio immediately, even if that work has not returned.
    func startTranscriptionJob(recovery: DictationRecoveryRecording?,
                               operation: @escaping @MainActor (Int) async -> Void) {
        jobGeneration &+= 1
        let owner = jobGeneration
        activeJobGeneration = owner
        finishingLiveOwner = owner
        finishingRecoveryRecording = recovery
        state = .transcribing
        job = Task { @MainActor in
            defer {
                recovery?.remove()
                cancelFinishingLiveCapture(ownedBy: owner)
                if activeJobGeneration == owner {
                    finishingRecoveryRecording = nil
                    activeJobGeneration = nil
                    unregisterCancelHotkey()
                    if state == .transcribing { state = .idle }
                    job = nil
                }
            }
            await operation(owner)
        }
    }

    private static func recoverCloudDictation(
        _ recovery: DictationRecoveryRecording?, samples: [Float]
    ) async throws -> (text: String, language: String?, model: String) {
        if let recovery {
            return try await Transcriber.shared.transcribeCloudFallback(fileURL: recovery.url)
        }
        return try await Transcriber.shared.transcribeCloudFallback(samples: samples)
    }

    private static func cloudFailureSummary(_ error: Error) -> String {
        if let feedError = error as? LiveAudioFeedError { return feedError.message }
        if error is LiveDictationConfigurationError { return "Missing Soniox key" }
        if error is APIKeyStoreError { return "Soniox key could not be read" }
        if let error = error as? SonioxTranscriberError {
            switch error {
            case .server(let code, _, _, _): return "Soniox server error \(code)"
            case .finalizationTimedOut: return "Finalization timed out"
            case .transport("Timed out sending audio to Soniox."): return "Soniox audio send timed out"
            case .transport("Timed out connecting to Soniox."): return "Soniox connection timed out"
            case .transport: return "Soniox connection or audio send failed"
            default: break
            }
        }
        return "Soniox stream ended unexpectedly"
    }

    private static func localModelLabel(for engine: String) -> String {
        Transcriber.configuredDecoder(for: engine, dictation: true)?.modelLabel ?? engine
    }

    private func registerCancelHotkey() {
        try? HotkeyManager.shared.register(id: HotkeyID.cancel, keyCode: 53, modifiers: 0) { [weak self] in
            self?.cancel()
        }
    }

    private func unregisterCancelHotkey() {
        HotkeyManager.shared.unregister(id: HotkeyID.cancel)
    }
}
