import AVFoundation
import FluidAudio
import Foundation

/// Quantized NVIDIA Nemotron Unified 0.6B. Core ML does the speech inference
/// locally, using one model for Czech, English, and the other supported languages.
actor NemotronEngine {
    static let shared = NemotronEngine()
    static let modelLabel = "nemotron-labs-unified-asr-0.6b"
    private var manager: UnifiedAsrManager?
    private var loadedLanguage: NemotronUnifiedLanguage?
    private var loadTask: Task<UnifiedAsrManager, Error>?
    private var offlineGeneration = 0
    private var streamingManager: StreamingUnifiedAsrManager?
    private var streamingLanguage: NemotronUnifiedLanguage?
    private var streamingLoadTask: Task<StreamingUnifiedAsrManager, Error>?
    private var streamingGeneration = 0
    private var streamingInUse = false
    private var offlineUsers = 0

    private static let modelDirectory = "nemotron-labs-unified-asr/coreml"
    private static let streamingCache = "StreamingDictation"
    private static let commonModelFiles = [
        "nemotron_unified_decoder.mlmodelc/model.mil",
        "nemotron_unified_joint_decision_single_step.mlmodelc/model.mil",
        "vocab.json"
    ]
    private static let streamingEncoder = "nemotron_unified_encoder_streaming_70_2_5_int8.mlmodelc"

    /// A single language can condition Nemotron. For several supported
    /// languages it detects automatically, since it cannot enforce a list.
    static func language(selected: String, allowed: [String]) -> NemotronUnifiedLanguage? {
        if selected != "auto" { return NemotronUnifiedLanguage(rawValue: selected) }
        guard allowed.allSatisfy({ NemotronUnifiedLanguage(rawValue: $0) != nil }) else { return nil }
        if allowed.count == 1 { return NemotronUnifiedLanguage(rawValue: allowed[0]) }
        return .auto
    }

    static func hasCachedModel(in modelsDirectory: URL) -> Bool {
        hasCachedFiles(in: modelsDirectory, ["nemotron_unified_encoder_int8.mlmodelc/model.mil"])
    }

    static func hasCachedStreamingModel(in modelsDirectory: URL) -> Bool {
        let base = modelsDirectory.appendingPathComponent(streamingCache)
        return hasCachedFiles(in: base, ["\(streamingEncoder)/model.mil", "\(streamingEncoder)/weights/weight.bin"])
    }

    private static func hasCachedFiles(in modelsDirectory: URL, _ encoderFiles: [String]) -> Bool {
        let directory = modelsDirectory.appendingPathComponent(modelDirectory)
        return (commonModelFiles + encoderFiles).allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    func isReady(language: NemotronUnifiedLanguage) -> Bool {
        manager != nil && loadedLanguage == language
    }

    func prepare(language: NemotronUnifiedLanguage) async {
        _ = try? await ensureLoaded(language: language)
    }

    func transcribe(samples: [Float], language: NemotronUnifiedLanguage) async throws -> String {
        offlineUsers += 1
        defer { offlineUsers -= 1 }
        let model = try await ensureLoaded(language: language)
        try Task.checkCancellation()
        return try await model.transcribe(samples)
    }

    func streamingIsReady(language: NemotronUnifiedLanguage) -> Bool {
        streamingManager != nil && streamingLanguage == language
    }

    func prepareStreaming(language: NemotronUnifiedLanguage) async -> Bool {
        if streamingIsReady(language: language) { return true }
        if streamingLanguage != language {
            unloadStreaming()
            streamingLanguage = language
        }

        let task: Task<StreamingUnifiedAsrManager, Error>
        if let loading = streamingLoadTask {
            task = loading
        } else {
            streamingGeneration &+= 1
            task = Task {
                let config = UnifiedConfig(chunkFrames: 2, rightFrames: 5, family: .nemotronMultilingual(language))
                let model = StreamingUnifiedAsrManager(config: config)
                // FluidAudio can repair this cache without evicting our offline encoder.
                let base = SettingsStore.shared.modelsDir.appendingPathComponent(Self.streamingCache)
                try await model.loadModels(to: base)
                try Task.checkCancellation()
                return model
            }
            streamingLoadTask = task
        }

        let owner = streamingGeneration
        do {
            let loaded = try await task.value
            guard owner == streamingGeneration, !task.isCancelled else { return false }
            streamingManager = loaded
        } catch {
            guard owner == streamingGeneration, !task.isCancelled else { return false }
            Log.warn("Nemotron streaming unavailable: \(error.localizedDescription)")
        }
        streamingLoadTask = nil
        return streamingIsReady(language: language)
    }

    func streamDictation(
        _ buffer: LiveAudioChunkBuffer,
        language: NemotronUnifiedLanguage,
        partial: @Sendable (String) async -> Void
    ) async throws -> String? {
        guard streamingLanguage == language, let streamingManager, !streamingInUse else { return nil }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MicRecorder.transcriptionSampleRate,
                                         channels: 1, interleaved: false),
              let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(LiveAudioChunkBuffer.packetSamples))
        else { return nil }
        streamingInUse = true
        defer { streamingInUse = false }
        try await streamingManager.reset()

        // RMS is measured on complete packets, so allow one packet at the edge of a pause.
        let pauseSamples = Int(UtteranceChunker().mergeGapSeconds * MicRecorder.transcriptionSampleRate)
            - LiveAudioChunkBuffer.packetSamples
        var quietSamples = 0
        var peakEnergy: Float = 0
        var utteranceActive = false
        var preRoll: [Float] = []
        var committed = ""
        var last = ""
        for await packet in buffer.stream {
            try Task.checkCancellation()
            if buffer.hasOverflowed { return nil }
            let rms = (packet.reduce(Float.zero) { $0 + $1 * $1 } / Float(packet.count)).squareRoot()
            peakEnergy = max(peakEnergy, rms)
            let isQuiet = rms < (SpeechPause.speechThreshold(peakEnergy: peakEnergy) ?? SpeechPause.absoluteThreshold)
            if !utteranceActive {
                if isQuiet {
                    preRoll = packet
                    continue
                }
                if !preRoll.isEmpty {
                    try await Self.append(preRoll, using: audio, to: streamingManager)
                    preRoll.removeAll()
                }
                utteranceActive = true
            }
            quietSamples = isQuiet ? quietSamples + packet.count : 0
            try await Self.append(packet, using: audio, to: streamingManager)

            let tail: String
            if quietSamples >= pauseSamples {
                // Start acoustic and language context afresh at a natural pause.
                // The RNNT decoder otherwise carries the preceding language across it.
                tail = ""
                let segment = Transcriber.sanitize(try await streamingManager.finish())
                committed = Self.join(committed, segment)
                try await streamingManager.reset()
                quietSamples = 0
                peakEnergy = 0
                utteranceActive = false
            } else {
                try await streamingManager.processBufferedAudio()
                _ = await streamingManager.consumeTokenTimings()
                tail = await streamingManager.getPartialTranscript()
            }
            let text = Self.join(committed, tail)
            try Task.checkCancellation()
            if !text.isEmpty, text != last {
                last = text
                await partial(text)
            }
        }
        try Task.checkCancellation()
        if buffer.hasOverflowed { return nil }
        if utteranceActive {
            let tail = Transcriber.sanitize(try await streamingManager.finish())
            committed = Self.join(committed, tail)
        }
        try Task.checkCancellation()
        return committed
    }

    private static func append(_ packet: [Float], using audio: AVAudioPCMBuffer,
                               to manager: StreamingUnifiedAsrManager) async throws {
        audio.frameLength = AVAudioFrameCount(packet.count)
        packet.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress, let channel = audio.floatChannelData?[0] else { return }
            channel.update(from: base, count: packet.count)
        }
        try await manager.appendAudio(audio)
    }

    private static func join(_ committed: String, _ tail: String) -> String {
        if committed.isEmpty { return tail }
        if tail.isEmpty { return committed }
        return committed + " " + tail
    }

    func unloadIfIdle() {
        guard !Task.isCancelled, !streamingInUse, offlineUsers == 0,
              streamingLoadTask == nil, loadTask == nil, streamingManager != nil || manager != nil else { return }
        unload()
        Log.info("Nemotron models released after inactivity")
    }

    func unloadStreamingIfIdle() {
        guard !streamingInUse, streamingLoadTask == nil else { return }
        unloadStreaming()
    }

    func unload() {
        unloadStreaming()
        unloadOffline()
    }

    func unloadStreaming() {
        streamingGeneration &+= 1
        streamingLoadTask?.cancel()
        streamingLoadTask = nil
        streamingManager = nil
        streamingLanguage = nil
    }

    private func unloadOffline() {
        offlineGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        manager = nil
        loadedLanguage = nil
    }

    private func ensureLoaded(language: NemotronUnifiedLanguage) async throws -> UnifiedAsrManager {
        if loadedLanguage != language { unloadOffline() }
        if let manager { return manager }
        let owner = offlineGeneration
        if let loadTask {
            let loaded = try await loadTask.value
            guard owner == offlineGeneration else { throw CancellationError() }
            return loaded
        }
        loadedLanguage = language
        let task = Task {
            Log.info("Loading Nemotron Unified ASR…")
            let models = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(language)))
            try await models.loadModels(to: SettingsStore.shared.modelsDir)
            try Task.checkCancellation()
            Log.info("Nemotron Unified ASR ready")
            return models
        }
        loadTask = task
        defer { if owner == offlineGeneration { loadTask = nil } }
        let loaded = try await task.value
        guard owner == offlineGeneration else { throw CancellationError() }
        manager = loaded
        return loaded
    }
}
