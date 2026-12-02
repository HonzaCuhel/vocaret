import AppKit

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
    private var pressStarted: Date?
    private var releasedDuration: TimeInterval?

    var isHeld: Bool { pressStarted != nil }
    var wasReleased: Bool { releasedDuration != nil }

    mutating func begin(at time: Date) {
        pressStarted = time
        releasedDuration = nil
    }

    mutating func release(at time: Date) {
        guard let pressStarted else { return }
        releasedDuration = time.timeIntervalSince(pressStarted)
        self.pressStarted = nil
    }

    func heldDuration(at time: Date) -> TimeInterval {
        releasedDuration ?? pressStarted.map { time.timeIntervalSince($0) } ?? 0
    }
}

/// Hotkey → record → transcribe → (optionally clean) → paste at caret.
@MainActor
public final class DictationController {
    public enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    public private(set) var state: State = .idle {
        didSet { CompanionModel.shared.capturing = state != .idle; onStateChange?(state) }
    }

    public var transcriptDestination: (() -> ((String) -> Void)?)?
    private var recordingDestination: ((String) -> Void)?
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
    private var speculative: (sampleCount: Int, task: Task<String, Error>)?
    private var speechWatcher: Task<Void, Never>?
    private var liveAudioBuffer: LiveAudioChunkBuffer?
    private var liveAudioTask: Task<CloudTranscript, Error>?
    /// Ownership moves here after recording stops so Esc can still close a
    /// stalled, potentially billable cloud stream while finalization is active.
    private var finishingLiveAudioTask: Task<CloudTranscript, Error>?
    private var finishingLiveOwner: Int?
    private var recordingNotice: String?
    private var recordingEngine = "whisper"
    private var recoveryRecording: DictationRecoveryRecording?
    private var finishingRecoveryRecording: DictationRecoveryRecording?
    private let makeLiveSession: (SonioxConfiguration) -> any LiveTranscriptionSession
    private let loadSonioxKey: () async throws -> String?


    public init() {
        recorder = MicRecorder()
        requestMicrophone = { await Permissions.requestMicrophone() }
        makeLiveSession = { SonioxTranscriber(configuration: $0, startTimeout: .seconds(5)) }
        loadSonioxKey = { try await AsyncAPIKeyAccess.shared.load(.soniox) }
    }

    init(requestMicrophone: @escaping @MainActor () async -> Bool,
         recorder: any DictationMicrophone = MicRecorder(),
         makeLiveSession: @escaping (SonioxConfiguration) -> any LiveTranscriptionSession = { SonioxTranscriber(configuration: $0) },
         loadSonioxKey: @escaping () async throws -> String? = { try await AsyncAPIKeyAccess.shared.load(.soniox) }) {
        self.requestMicrophone = requestMicrophone
        self.recorder = recorder
        self.makeLiveSession = makeLiveSession
        self.loadSonioxKey = loadSonioxKey
    }

    /// Shorter than this and the press counts as a tap (toggle mode) rather
    /// than a hold, so a quick tap-speak-tap still works.
    private static let holdThreshold: TimeInterval = 0.35
    private var gesture = DictationGestureState()

    /// Hotkey went down.
    public func toggle() {
        switch state {
        case .idle:
            guard !isStarting, !CompanionModel.shared.capturing else { return }
            CompanionModel.shared.capturing = true
            if CompanionModel.shared.mode == .meeting { CompanionModel.shared.mode = .dictation }
            gesture.begin(at: Date())
            start()
        case .recording:
            gesture = DictationGestureState()
            finish()
        case .transcribing:
            break // ignore presses while a transcription is in flight; Esc cancels
        }
    }

    /// Hotkey came back up. In push-to-talk mode a held key ends the recording
    /// and inserts immediately; a quick tap leaves it recording until the next
    /// press.
    public func hotkeyReleased() {
        guard SettingsStore.shared.pushToTalk, gesture.isHeld else { return }
        gesture.release(at: Date())
        // Released before the mic finished starting (permission check, engine
        // start): remember it so start() can honour it instead of recording on.
        if isStarting {
            return
        }
        guard state == .recording, gesture.heldDuration(at: Date()) >= Self.holdThreshold else { return }
        gesture = DictationGestureState()
        finish()
    }

    public func cancel() {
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
            CompanionModel.shared.capturing = false
            HUD.shared.hide(immediately: true)
            return
        }
        switch state {
        case .recording:
            HotkeyManager.shared.endReleaseWatch()
            cancelSpeculation()
            cancelLiveCapture()
            _ = recorder.stop()
            recoveryRecording?.remove()
            recoveryRecording = nil
            MediaPauser.shared.resumeIfPaused()
            unregisterCancelHotkey()
            SoundPlayer.play(.stop)
            HUD.shared.hide(immediately: true)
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
            HUD.shared.hide(immediately: true)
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
        recordingNotice = nil
        isStarting = true
        startupGeneration &+= 1
        let owner = startupGeneration
        HUD.shared.beginDictation(status: L("Preparing microphone…"), hint: L("Esc cancels"))
        registerCancelHotkey()
        startupTask = Task { @MainActor in
            defer {
                if startupGeneration == owner {
                    isStarting = false
                    startupTask = nil
                    if state == .idle {
                        CompanionModel.shared.capturing = false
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
            recordingEngine = SettingsStore.shared.asrEngine
            recorder.onInterrupted = { [weak self] error in
                guard let self, self.startupGeneration == owner else { return }
                self.handleInterruption(error)
            }
            MediaPauser.shared.pauseIfPlaying()
            let captureStart = ContinuousClock.now
            do {
                if recordingEngine == "soniox" {
                    let recording = try DictationRecoveryRecording()
                    recoveryRecording = recording
                    let buffer = LiveAudioChunkBuffer(capacity: 120)
                    liveAudioBuffer = buffer
                    recorder.onSamples = { buffer.yield($0) }
                    try recorder.startToFile(url: recording.url)
                    // Audio is disk-backed from the first callback. The cloud
                    // task owns the connection, feed, and final transcript.
                    liveAudioTask = Task { [weak self] in
                        guard let self else { throw CancellationError() }
                        return try await self.streamDictation(owner: owner, buffer: buffer)
                    }
                } else {
                    try recorder.startInMemory()
                }
            } catch {
                guard startupGeneration == owner, !Task.isCancelled else { return }
                cancelLiveCapture()
                _ = recorder.stop()
                recoveryRecording = nil
                MediaPauser.shared.resumeIfPaused()
                SoundPlayer.play(.error)
                HUD.shared.flash("Could not start recording: \(error.localizedDescription)")
                return
            }
            Log.info("Dictation microphone ready in \(captureStart.duration(to: .now))")
            SoundPlayer.play(.start)
            state = .recording
            if recordingEngine != "soniox" { startSpeechWatcher() }
            if SettingsStore.shared.pushToTalk {
                let settings = SettingsStore.shared
                HotkeyManager.shared.beginReleaseWatch(
                    keyCode: settings.dictationKeyCode,
                    modifiers: settings.dictationModifiers
                ) { [weak self] in
                    self?.hotkeyReleased()
                }
            }
            let hotkey = SettingsStore.shared.dictationHotkeyLabel
            let heldDuration = gesture.heldDuration(at: Date())
            let holding = SettingsStore.shared.pushToTalk && gesture.isHeld
            HUD.shared.beginRecording(
                status: recordingNotice ?? (recordingEngine == "soniox" ? L("Live · Soniox") : L("Local transcription")),
                hint: holding
                    ? "\(L("Release to insert")) · \(hotkey) · \(L("Esc cancels"))"
                    : "\(L("Press to insert")) · \(hotkey) · \(L("Esc cancels"))",
                reopen: false, level: { [weak recorder] in recorder?.level ?? 0 }
            )
            registerCancelHotkey()

            // The key was already let go while we were starting up.
            if gesture.wasReleased, SettingsStore.shared.pushToTalk, heldDuration >= Self.holdThreshold {
                gesture = DictationGestureState()
                finish()
            }
        }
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

    private struct CloudTranscript: Sendable {
        let text: String
        let language: String?
    }

    private func streamDictation(owner: Int, buffer: LiveAudioChunkBuffer) async throws -> CloudTranscript {
        do {
            guard let apiKey = try await loadSonioxKey() else {
                throw LiveDictationConfigurationError.missingSonioxKey
            }
            try Task.checkCancellation()
            let settings = SettingsStore.shared
            let explicitHints = settings.language == "auto" ? settings.autoLanguages : [settings.language]
            let hints = explicitHints.isEmpty
                ? SonioxConfiguration.preferredLanguageHints(Locale.preferredLanguages) : explicitHints
            let session = makeLiveSession(SonioxConfiguration(
                apiKey: apiKey,
                region: SonioxRegion(rawValue: settings.sonioxRegion) ?? .eu,
                languageHints: hints,
                terms: Self.sonioxTerms(from: Vocabulary.shared.terms),
                languageHintsStrict: !explicitHints.isEmpty
            ))
            return try await withTaskCancellationHandler {
                do {
                    let connectionStart = ContinuousClock.now
                    try await session.start { [weak self] partial in
                        await MainActor.run { [weak self] in
                            guard let self, self.startupGeneration == owner,
                                  self.state != .idle else { return }
                            HUD.shared.updatePartial(partial)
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
                    let text = try await session.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                    return CloudTranscript(text: text, language: await session.detectedLanguage())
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

    /// While recording, watch for a pause in speech and start transcribing what
    /// we have so far. People pause before they let go of the key, so by the
    /// time they do the text is usually already decoded — which is where the
    /// perceived latency of a dictation actually goes.
    private func startSpeechWatcher() {
        speechWatcher?.cancel()
        speechWatcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.speculateIfSpeechPaused()
            }
        }
    }

    private func speculateIfSpeechPaused() async {
        guard state == .recording else { return }
        let activity = recorder.activitySnapshot()
        guard SpeechPause.shouldSpeculate(
            on: activity,
            alreadySpeculatedCount: speculative?.sampleCount ?? 0
        ) else { return }

        // The full copy is now made only when a real pause triggers a decode,
        // not on every 150 ms watcher tick.
        let samples = recorder.snapshot()

        speculative?.task.cancel()
        let rate = MicRecorder.whisperSampleRate
        let count = samples.count
        let task = Task.detached(priority: .userInitiated) {
            try await Transcriber.shared.transcribe(samples: samples)
        }
        speculative = (count, task)
        Task { [weak self] in
            guard let text = try? await task.value,
                  let self,
                  self.state == .recording,
                  self.speculative?.sampleCount == count else { return }
            HUD.shared.updatePartial(text)
        }
        Log.info("Speculating on \(String(format: "%.1f", Double(count) / rate))s after a pause")
    }

    private func cancelSpeculation() {
        speechWatcher?.cancel()
        speechWatcher = nil
        speculative?.task.cancel()
        speculative = nil
    }

    /// The speculative result is only usable if the audio recorded after it was
    /// silence — otherwise the user said something it never heard.
    private func usableSpeculation(finalSamples: [Float]) -> Task<String, Error>? {
        guard let speculative else { return nil }
        guard SpeechPause.covers(speculative.sampleCount, of: finalSamples) else {
            Log.info("Speech continued after the pause — transcribing the whole clip")
            return nil
        }
        return speculative.task
    }

    private func finish() {
        let destination = recordingDestination
        HotkeyManager.shared.endReleaseWatch()
        speechWatcher?.cancel()
        speechWatcher = nil
        let activity = recorder.activitySnapshot()
        let samples = recorder.stop()
        let recovery = recoveryRecording
        recoveryRecording = nil
        recorder.onSamples = nil
        let headStart = usableSpeculation(finalSamples: samples)
        speculative = nil

        // Flush the last packet; the cloud task drains the buffered audio and
        // finalizes even when the user stops before the connection is ready.
        liveAudioBuffer?.finish()
        liveAudioBuffer = nil
        let audioTaskBeingFinalized = liveAudioTask
        liveAudioTask = nil
        finishingLiveAudioTask = audioTaskBeingFinalized

        MediaPauser.shared.resumeIfPaused()
        let recordingSeconds = Double(activity.sampleCount) / MicRecorder.whisperSampleRate
        let transcriptionStarted = Date()
        let engine = recordingEngine
        SoundPlayer.play(.stop)
        state = .transcribing
        HUD.shared.beginTranscribing(
            status: engine == "soniox" ? L("Finalizing…") : L("Transcribing locally…"),
            hint: L("Esc cancels")
        )
        // Remember where the text should go — the user may switch apps while
        // we transcribe, and we must not paste into an unrelated window.
        let targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        startTranscriptionJob(recovery: recovery) { [self] thisJobGeneration in
            do {
                let hasLocalSpeech = recovery != nil
                    ? activity.peakEnergy > UtteranceChunker().absoluteThreshold
                    : !UtteranceChunker().chunks(in: samples).isEmpty
                var cloudText: String?
                var cloudLanguage: String?
                var cloudFailure: String?
                if let audioTaskBeingFinalized {
                    do {
                        let result = try await audioTaskBeingFinalized.value
                        cloudText = result.text
                        cloudLanguage = result.language
                        if result.text.isEmpty { cloudFailure = "No text returned" }
                    } catch {
                        try Task.checkCancellation()
                        cloudFailure = Self.cloudFailureSummary(error)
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
                    transcriptLanguage = SettingsStore.shared.language == "auto"
                        ? cloudLanguage
                        : SettingsStore.shared.language
                case .transcribeLocally:
                    if let cloudFailure {
                        Log.warn("Soniox unavailable; using retained local audio (\(cloudFailure))")
                        HUD.shared.clearPartial()
                        HUD.shared.update(L("Cloud unavailable · Local fallback"))
                    }
                    if engine == "soniox" {
                        let fallback: (text: String, language: String?)
                        if let recovery {
                            fallback = try await Transcriber.shared.transcribeCloudFallback(fileURL: recovery.url)
                        } else {
                            fallback = try await Transcriber.shared.transcribeCloudFallback(samples: samples)
                        }
                        text = fallback.text
                        transcriptLanguage = fallback.language
                    } else if let headStart {
                        text = try await headStart.value
                        transcriptLanguage = await Transcriber.shared.lastLanguage
                    } else {
                        text = try await Transcriber.shared.transcribe(samples: samples)
                        transcriptLanguage = await Transcriber.shared.lastLanguage
                    }
                    modelLabel = Self.localModelLabel(for: engine)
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
                let finalized = try await DictationFinalizer.finalize(
                    rawText: text,
                    recordingSeconds: recordingSeconds,
                    transcriptionStarted: transcriptionStarted,
                    model: modelLabel,
                    cleanup: nil,
                    learnCorrections: { Vocabulary.shared.learn(from: $0, to: $1) },
                    correct: {
                        TranscriptCorrector.apply($0, vocabulary: Vocabulary.shared, language: transcriptLanguage)
                    }
                )
                try await DictationFinalizer.deliver(
                    finalized,
                    history: .shared,
                    present: {
                        CompanionModel.shared.noteDictation($0)
                        HUD.shared.updatePartial($0)
                    },
                    insert: {
                        if let destination {
                            destination($0)
                            return nil
                        }
                        return await TextInserter.insert($0, targetPID: targetPID)
                    }
                )
                try Task.checkCancellation()
                HUD.shared.hide(immediately: true)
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
        let settings = SettingsStore.shared
        if engine == "parakeet" { return ParakeetEngine.modelLabel }
        if engine == "nemotron", NemotronEngine.language(selected: settings.language, allowed: settings.autoLanguages) != nil {
            return NemotronEngine.modelLabel
        }
        return settings.whisperModel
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
