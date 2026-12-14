import Foundation
import FluidAudio

public enum TranscriberError: LocalizedError {
    case unsupportedLanguage

    public var errorDescription: String? {
        L("The selected languages are unavailable on this Mac. Choose a supported language in Settings.")
    }
}

/// Coordinates local speech models for dictation and meetings.
public actor Transcriber {
    public static let shared = Transcriber()

    /// Language of the most recent decode, for callers that want to know what
    /// they are looking at (the vocabulary corrector treats a word differently
    /// inside a Czech sentence than inside an English one).
    private var _lastLanguage: String?
    public var lastLanguage: String? { _lastLanguage }
    private var unloadTask: Task<Void, Never>?
    private let nemotronIdleDelay: Duration
    private var nemotronIdleTask: Task<Void, Never>?
    private var activeStreamingDictations = 0
    private var activePreparations = 0
    /// Releases only the fallback models owned by the current engine selection.
    private var modelGeneration = 0
    private var activeMeetings = 0
    private var decodeInProgress = false
    private var decodeWaiters: [CheckedContinuation<Void, Never>] = []

    init(nemotronIdleDelay: Duration = .seconds(60)) {
        self.nemotronIdleDelay = nemotronIdleDelay
    }

    // Actors reenter at await; Core ML inference still needs explicit exclusion
    // when live meetings and dictation share the selected model.
    private func acquireDecode() async {
        cancelNemotronIdleUnload()
        if !decodeInProgress { decodeInProgress = true; return }
        await withCheckedContinuation { decodeWaiters.append($0) }
    }

    private func releaseDecode() {
        if decodeWaiters.isEmpty {
            decodeInProgress = false
            scheduleNemotronIdleUnload()
        } else {
            decodeWaiters.removeFirst().resume()
        }
    }

    public var isReady: Bool {
        get async {
            let settings = SettingsStore.shared
            let engine = settings.dictationEngine
            switch ModelLifecyclePolicy.preloadTarget(engine: engine) {
            case .none:
                return (try? await AsyncAPIKeyAccess.shared.load(.soniox)) != nil
            case .parakeet, .nemotron:
                switch Self.configuredDecoder(for: engine, dictation: true) {
                case .parakeet:
                    return await ParakeetEngine.shared.isReady
                case .nemotron(let language):
                    if await NemotronEngine.shared.streamingIsReady(language: language) { return true }
                    return await NemotronEngine.shared.isReady(language: language)
                case nil: return false
                }
            }
        }
    }

    /// Prepare the batch model for file transcription.
    public func preload() async {
        await prepare(engine: SettingsStore.shared.asrEngine)
    }

    /// Only load an existing Nemotron stream in the background. Downloads
    /// and repair are reserved for an explicit recording.
    static var shouldPreloadForDictation: Bool {
        let settings = SettingsStore.shared
        let engine = settings.dictationEngine
        let cached = engine == "nemotron" && settings.keepModelLoaded
            && NemotronEngine.language(selected: settings.dictationLanguage, allowed: settings.dictationAutoLanguages) != nil
            && NemotronEngine.hasCachedStreamingModel(in: settings.modelsDir)
        return ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: engine,
            keepLoaded: settings.keepModelLoaded, cachedStream: cached)
    }

    func preloadForDictation() async {
        guard activeMeetings == 0, !Task.isCancelled, Self.shouldPreloadForDictation else { return }
        let engine = SettingsStore.shared.dictationEngine
        if engine == "nemotron", let language = nemotronLanguage {
            beginPreparation()
            defer { endPreparation() }
            _ = await NemotronEngine.shared.prepareStreaming(language: language, cachedOnly: true)
        } else if engine == "parakeet" {
            await prepare(engine: engine, dictation: true)
        }
    }

    func streamLocalDictation(
        _ buffer: LiveAudioChunkBuffer, language: NemotronUnifiedLanguage,
        partial: @Sendable (String) async -> Void
    ) async throws -> String? {
        // A meeting already owns the batch decoder. Dictation can also use it
        // when finished, so don't allocate its separate streaming encoder.
        guard activeMeetings == 0 else { return nil }
        unloadTask?.cancel()
        unloadTask = nil
        cancelNemotronIdleUnload()
        activeStreamingDictations += 1
        defer {
            activeStreamingDictations -= 1
            scheduleNemotronIdleUnload()
        }
        guard !Task.isCancelled, await NemotronEngine.shared.prepareStreaming(language: language) else { return nil }
        try Task.checkCancellation()
        return try await NemotronEngine.shared.streamDictation(buffer, language: language, partial: partial)
    }

    func applyModelResidencyPreference() async {
        await preloadForDictation()
        scheduleNemotronIdleUnload()
        scheduleUnloadIfConfigured()
    }

    private var nemotronLanguage: NemotronUnifiedLanguage? {
        let settings = SettingsStore.shared
        return NemotronEngine.language(selected: settings.dictationLanguage, allowed: settings.dictationAutoLanguages)
    }

    func cloudFallbackIsReady() async -> Bool {
        guard let language = nemotronLanguage else { return false }
        return await NemotronEngine.shared.isReady(language: language)
    }

    private func prepare(engine: String, dictation: Bool = false) async {
        beginPreparation()
        defer { endPreparation() }
        guard engine != "soniox" else { return }
        switch try? decoder(for: engine, dictation: dictation) {
        case .parakeet: await ParakeetEngine.shared.preload()
        case .nemotron(let language): await NemotronEngine.shared.prepare(language: language)
        case nil: break
        }
    }

    /// Keep the batch model resident through silent stretches. Soniox meetings
    /// acquire this lease only for recovery.
    func beginMeeting(engine: String) async {
        activeMeetings += 1
        cancelNemotronIdleUnload()
        unloadTask?.cancel()
        unloadTask = nil
        if activeStreamingDictations == 0 { await NemotronEngine.shared.unloadStreamingIfIdle() }
        await prepare(engine: engine)
    }

    func endMeeting(releaseForNotes: Bool = false) async {
        activeMeetings = max(0, activeMeetings - 1)
        guard activeMeetings == 0 else { return }
        if releaseForNotes && !localModelsInUse {
            await unload()
        } else if SettingsStore.shared.asrEngine == "soniox" {
            await unload(keepingNemotron: true)
        } else {
            scheduleUnloadIfConfigured()
        }
        scheduleNemotronIdleUnload()
    }

    func transcribeMeetingChunk(samples: [Float], offset: Double, engine: String) async throws -> [SpokenSegment] {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        let decoder = try decoder(for: engine)
        return try await transcribeMeetingWindow(decoder, samples, offset: offset)
    }

    public func unload() async { await unload(keepingNemotron: false) }

    private func unload(keepingNemotron: Bool) async {
        modelGeneration &+= 1
        unloadTask?.cancel()
        unloadTask = nil
        _lastLanguage = nil
        if !keepingNemotron { cancelNemotronIdleUnload() }
        await ParakeetEngine.shared.unload()
        if !keepingNemotron { await NemotronEngine.shared.unload() }
    }

    /// Keep a compatible local stream when only the meeting route changes.
    public func selectEngine(_ engine: String) async {
        let settings = SettingsStore.shared
        guard ModelLifecyclePolicy.shouldApplySelection(requestedEngine: engine, currentEngine: settings.asrEngine)
        else { return }
        let keepNemotron = ModelLifecyclePolicy.keepsNemotronWarm(engine: settings.dictationEngine,
            compatibleLanguage: nemotronLanguage != nil, cached: NemotronEngine.hasCachedModel(in: settings.modelsDir),
            keepLoaded: settings.keepModelLoaded)
        await unload(keepingNemotron: keepNemotron)
        guard ModelLifecyclePolicy.shouldApplySelection(requestedEngine: engine, currentEngine: settings.asrEngine) else { return }
        if settings.dictationEngine != "nemotron", activeStreamingDictations == 0 {
            await NemotronEngine.shared.unloadStreamingIfIdle()
        }
        await preloadForDictation()
        scheduleNemotronIdleUnload()
    }

    enum Decoder: Equatable {
        case parakeet(String?)
        case nemotron(NemotronUnifiedLanguage)

        var modelLabel: String {
            switch self {
            case .parakeet: return ParakeetEngine.modelLabel
            case .nemotron: return NemotronEngine.modelLabel
            }
        }
    }

    static func decoder(for engine: String, selected: String, allowed: [String]) -> Decoder? {
        if engine != "parakeet", let language = NemotronEngine.language(selected: selected, allowed: allowed) {
            return .nemotron(language)
        }
        let requested = selected == "auto" ? allowed : [selected]
        guard requested.allSatisfy(ParakeetEngine.supportedLanguageCodes.contains) else { return nil }
        return .parakeet(requested.count == 1 ? requested[0] : nil)
    }

    static func configuredDecoder(for engine: String, dictation: Bool = false) -> Decoder? {
        let settings = SettingsStore.shared
        let language = dictation ? settings.dictationLanguage : settings.language
        let allowed = dictation ? settings.dictationAutoLanguages : settings.autoLanguages
        return decoder(for: engine, selected: language, allowed: allowed)
    }

    /// Recovery uses the default local model for supported languages. This
    /// configuration never initiates another cloud request.
    static let localRecoveryEngine = "nemotron"

    private func decoder(for engine: String, dictation: Bool = false) throws -> Decoder {
        guard let decoder = Self.configuredDecoder(for: engine, dictation: dictation) else {
            throw TranscriberError.unsupportedLanguage
        }
        return decoder
    }

    /// Split automatic Nemotron dictation at natural pauses so changing
    /// languages starts a fresh recognition context.
    public func transcribe(samples: [Float]) async throws -> String {
        try await transcribe(samples: samples, engine: SettingsStore.shared.asrEngine, dictation: false)
    }

    func transcribe(samples: [Float], engine: String, dictation: Bool = true) async throws -> String {
        // Skip clips under 0.3 s.
        guard samples.count > Int(MicRecorder.transcriptionSampleRate * 0.3) else { return "" }
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        let decoder = try decoder(for: engine, dictation: dictation)
        defer { scheduleUnloadIfConfigured() }

        let ranges = UtteranceChunker().chunks(in: samples)
        guard !ranges.isEmpty else { return "" }
        let windowSamples = Int(MicRecorder.transcriptionSampleRate * 30)
        if samples.count <= windowSamples, decoder != .nemotron(.auto) || ranges.count == 1 {
            let segments = try await transcribeChunk(decoder, samples, offset: 0)
            return segments.map(\.text).joined(separator: " ")
        }

        var parts: [String] = []
        for range in ranges {
            try Task.checkCancellation()
            let offset = Double(range.lowerBound) / MicRecorder.transcriptionSampleRate
            let segments = try await transcribeChunk(decoder, Array(samples[range]), offset: offset)
            parts.append(contentsOf: segments.map(\.text))
        }
        return parts.joined(separator: " ")
    }

    /// Cloud recovery uses the same local language policy as offline speech,
    /// and releases its transient model according to the residency preference.
    func transcribeCloudFallback(samples: [Float]) async throws -> (text: String, language: String?, model: String) {
        let fallbackGeneration = modelGeneration
        do {
            let engine = Self.localRecoveryEngine
            let model = try decoder(for: engine, dictation: true).modelLabel
            let text = try await transcribe(samples: samples, engine: engine)
            let output = (text: text, language: _lastLanguage, model: model)
            await unloadCloudFallbackIfStillOwned(generation: fallbackGeneration)
            return output
        } catch {
            await unloadCloudFallbackIfStillOwned(generation: fallbackGeneration)
            throw error
        }
    }

    func transcribeCloudFallback(fileURL: URL) async throws -> (text: String, language: String?, model: String) {
        let fallbackGeneration = modelGeneration
        do {
            let engine = Self.localRecoveryEngine
            let decoder = try decoder(for: engine, dictation: true)
            await acquireDecode()
            let segments: [SpokenSegment]
            do {
                defer { releaseDecode() }
                try Task.checkCancellation()
                segments = try await transcribeFile(decoder, fileURL: fileURL)
            }
            let output = (text: segments.map(\.text).joined(separator: " "), language: _lastLanguage,
                model: decoder.modelLabel)
            await unloadCloudFallbackIfStillOwned(generation: fallbackGeneration)
            return output
        } catch {
            await unloadCloudFallbackIfStillOwned(generation: fallbackGeneration)
            throw error
        }
    }

    private func unloadCloudFallbackIfStillOwned(generation: Int) async {
        guard activeMeetings == 0, ModelLifecyclePolicy.shouldUnloadCloudFallback(
            startingGeneration: generation,
            currentGeneration: modelGeneration,
            currentEngine: SettingsStore.shared.asrEngine
        ) else { return }
        await unload(keepingNemotron: true)
        scheduleNemotronIdleUnload()
    }

    /// Meeting path: audio file in, timestamped segments out. Always chunked
    /// per utterance so bilingual conversations keep both languages — and
    /// every chunk is detected on its own, as in dictation: a one-word
    /// "Yes" after a Czech turn must not be decoded as Czech.
    public func transcribe(fileURL: URL) async throws -> [SpokenSegment] {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        let decoder = try decoder(for: SettingsStore.shared.asrEngine)
        defer { scheduleUnloadIfConfigured() }
        return try await transcribeFile(decoder, fileURL: fileURL)
    }

    func transcribeMeetingFile(fileURL: URL, engine: String, startingAt seconds: Double = 0) async throws -> [SpokenSegment] {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        let decoder = try decoder(for: engine)
        return try await transcribeFile(decoder, fileURL: fileURL, startingAt: seconds)
    }

    // MARK: - Chunked / language-aware decoding

    private func transcribeFile(_ decoder: Decoder, fileURL: URL, startingAt seconds: Double = 0) async throws -> [SpokenSegment] {
        let reader = try MeetingAudioFileReader(url: fileURL, startingAt: seconds)
        var chunker = StreamingUtteranceChunker()
        var segments: [SpokenSegment] = []
        while let samples = try reader.next() {
            for chunk in chunker.append(samples) {
                try Task.checkCancellation()
                segments += try await transcribeMeetingWindow(decoder, chunk.samples,
                    offset: reader.startTime + Double(chunk.startSample) / MicRecorder.transcriptionSampleRate)
            }
        }
        for chunk in chunker.finish() {
            try Task.checkCancellation()
            segments += try await transcribeMeetingWindow(decoder, chunk.samples,
                offset: reader.startTime + Double(chunk.startSample) / MicRecorder.transcriptionSampleRate)
        }
        return segments
    }

    private func transcribeMeetingWindow(
        _ decoder: Decoder, _ samples: [Float], offset: Double
    ) async throws -> [SpokenSegment] {
        var segments = try await transcribeChunk(decoder, samples, offset: offset)
        guard case .nemotron(let hint) = decoder, segments.isEmpty else { return segments }

        for range in MeetingChunkRetry.ranges(in: samples) {
            try Task.checkCancellation()
            let start = offset + Double(range.lowerBound) / MicRecorder.transcriptionSampleRate
            segments += try await transcribeChunk(decoder, Array(samples[range]), offset: start)
        }
        if !segments.isEmpty, hint != .auto { _lastLanguage = hint.rawValue }
        return segments
    }

    private func transcribeChunk(_ decoder: Decoder, _ samples: [Float], offset: Double) async throws -> [SpokenSegment] {
        _lastLanguage = nil
        let text: String
        let language: String?
        switch decoder {
        case .nemotron(let hint):
            text = try await NemotronEngine.shared.transcribe(samples: samples, language: hint)
            language = hint == .auto ? nil : hint.rawValue
        case .parakeet(let hint):
            let result = try await ParakeetEngine.shared.transcribe(samples: samples, language: hint)
            text = result.text
            language = hint
            if result.confidence < 0.6 {
                Log.warn("Parakeet low confidence \(result.confidence) for chunk at \(offset)s")
            }
        }
        try Task.checkCancellation()
        let clean = Self.sanitize(text)
        guard !clean.isEmpty else { return [] }
        _lastLanguage = language
        return [SpokenSegment(start: offset, end: offset + Double(samples.count) / MicRecorder.transcriptionSampleRate, text: clean)]
    }

    private func beginPreparation() {
        activePreparations += 1
        cancelNemotronIdleUnload()
    }

    private func endPreparation() {
        activePreparations -= 1
        scheduleNemotronIdleUnload()
    }

    private var localModelsInUse: Bool {
        activeMeetings > 0 || activeStreamingDictations > 0 || activePreparations > 0 || decodeInProgress
    }

    private func cancelNemotronIdleUnload() {
        nemotronIdleTask?.cancel()
        nemotronIdleTask = nil
    }

    private func scheduleNemotronIdleUnload() {
        guard !localModelsInUse else { return }
        cancelNemotronIdleUnload()
        let delay = SettingsStore.shared.keepModelLoaded ? nemotronIdleDelay : .zero
        nemotronIdleTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.unloadIdleNemotron()
        }
    }

    private func unloadIdleNemotron() async {
        guard !Task.isCancelled, !localModelsInUse else { return }
        let settings = SettingsStore.shared
        let keepStream = settings.keepModelLoaded && settings.dictationEngine == "nemotron"
        await NemotronEngine.shared.unloadIfIdle(keepingStreamFor: keepStream ? nemotronLanguage : nil)
    }

    /// When the user opts out of keeping the model resident, drop it after
    /// 10 idle minutes so the RAM (mostly mmapped weights) is fully returned.
    private func scheduleUnloadIfConfigured() {
        guard activeMeetings == 0, !SettingsStore.shared.keepModelLoaded else { return }
        unloadTask?.cancel()
        unloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600 * 1_000_000_000)
            await self?.unloadInactiveModels()
        }
    }

    private func unloadInactiveModels() async {
        guard !Task.isCancelled, !localModelsInUse, !SettingsStore.shared.keepModelLoaded else { return }
        await unload()
    }

    /// Strip model control tokens and surrounding whitespace.
    static func sanitize(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
