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
    typealias StreamLoader = @Sendable (NemotronUnifiedLanguage, Bool) async throws -> StreamingUnifiedAsrManager
    private let loadStream: StreamLoader
    private var streamingLoad: (task: Task<StreamingUnifiedAsrManager, Error>, cachedOnly: Bool)?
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

    init(loadStream: @escaping StreamLoader = { try await NemotronEngine.loadStreamingModel($0, cachedOnly: $1) }) {
        self.loadStream = loadStream
    }

    private static func loadStreamingModel(_ language: NemotronUnifiedLanguage,
                                           cachedOnly: Bool) async throws -> StreamingUnifiedAsrManager {
        let config = UnifiedConfig(chunkFrames: 2, rightFrames: 5, family: .nemotronMultilingual(language))
        let model = StreamingUnifiedAsrManager(config: config)
        let base = SettingsStore.shared.modelsDir.appendingPathComponent(Self.streamingCache)
        let started = ContinuousClock.now
        if cachedOnly {
            try await model.loadModels(from: base.appendingPathComponent(Self.modelDirectory))
        } else {
            // FluidAudio can repair this cache without evicting our offline encoder.
            try await model.loadModels(to: base)
        }
        try Task.checkCancellation()
        Log.info("Nemotron streaming ready in \(started.duration(to: .now))")
        return model
    }

    func prepareStreaming(language: NemotronUnifiedLanguage, cachedOnly: Bool = false) async -> Bool {
        if streamingIsReady(language: language) { return true }
        if streamingLanguage != language {
            unloadStreaming()
            streamingLanguage = language
        }

        let task: Task<StreamingUnifiedAsrManager, Error>
        let joinedPreload = streamingLoad?.cachedOnly == true && !cachedOnly
        if let loading = streamingLoad {
            task = loading.task
        } else {
            streamingGeneration &+= 1
            task = Task { try await loadStream(language, cachedOnly) }
            streamingLoad = (task, cachedOnly)
        }

        let owner = streamingGeneration
        do {
            let loaded = try await task.value
            guard owner == streamingGeneration, !task.isCancelled else { return false }
            streamingManager = loaded
        } catch {
            guard owner == streamingGeneration, !task.isCancelled else { return false }
            // An explicit dictation that joined a failed cache-only load
            // still gets the normal download/repair attempt, exactly once.
            if joinedPreload, !Task.isCancelled {
                streamingLoad = nil
                return await prepareStreaming(language: language)
            }
            Log.warn("Nemotron streaming unavailable: \(error.localizedDescription)")
        }
        streamingLoad = nil
        return streamingIsReady(language: language)
    }

    func streamDictation(
        _ buffer: LiveAudioChunkBuffer,
        language: NemotronUnifiedLanguage,
        partial: @Sendable (String) async -> Void
    ) async throws -> String? {
        guard streamingLanguage == language, let streamingManager, !streamingInUse else { return nil }
        streamingInUse = true
        defer { streamingInUse = false }
        do {
            let text = try await consume(buffer, language: language, using: streamingManager, partial: partial)
            // Keep weights warm, but discard audio, tokens and decoder state between uses.
            try await streamingManager.reset()
            return text
        } catch {
            try? await streamingManager.reset()
            throw error
        }
    }

    private func consume(
        _ buffer: LiveAudioChunkBuffer, language: NemotronUnifiedLanguage,
        using streamingManager: StreamingUnifiedAsrManager, partial: @Sendable (String) async -> Void
    ) async throws -> String? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MicRecorder.transcriptionSampleRate,
                                         channels: 1, interleaved: false),
              let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(LiveAudioChunkBuffer.packetSamples))
        else { return nil }

        // RMS is measured on complete packets, so allow one packet at the edge of a pause.
        let pauseSamples = Int(UtteranceChunker().mergeGapSeconds * MicRecorder.transcriptionSampleRate)
            - LiveAudioChunkBuffer.packetSamples
        var quietSamples = 0
        var peakEnergy: Float = 0
        var utteranceActive = false
        var preRoll: [Float] = []
        var committed = ""
        var last = ""
        var segmentSamples = 0
        var lastTokenTime: Double?
        var mayOverlapReplaySeam = false
        var gaps: [StreamingSpeechGap] = []
        var lastCandidateStart = -LiveAudioChunkBuffer.packetSamples
        for await packet in buffer.stream {
            try Task.checkCancellation()
            if buffer.hasOverflowed { return nil }
            let rms = (packet.reduce(Float.zero) { $0 + $1 * $1 } / Float(packet.count)).squareRoot()
            peakEnergy = max(peakEnergy, rms)
            let threshold = SpeechPause.speechThreshold(peakEnergy: peakEnergy) ?? SpeechPause.absoluteThreshold
            let isQuiet = rms < threshold
            if !utteranceActive {
                if isQuiet {
                    preRoll = packet
                    continue
                }
                if !preRoll.isEmpty {
                    try await Self.append(preRoll, using: audio, to: streamingManager)
                    segmentSamples = preRoll.count
                    preRoll.removeAll()
                }
                utteranceActive = true
            }
            quietSamples = isQuiet ? quietSamples + packet.count : 0
            if language == .auto {
                for index in gaps.indices { gaps[index].append(packet, voiced: !isQuiet) }
                if let offset = StreamingSpeechGap.quietOffset(in: packet, threshold: threshold),
                   segmentSamples + offset - lastCandidateStart >= LiveAudioChunkBuffer.packetSamples {
                    lastCandidateStart = segmentSamples + offset
                    var gap = StreamingSpeechGap(start: lastCandidateStart)
                    gap.append(Array(packet.dropFirst(offset)), voiced: false)
                    gaps.append(gap)
                }
            }
            segmentSamples += packet.count
            try await Self.append(packet, using: audio, to: streamingManager)

            var tail: String
            if quietSamples >= pauseSamples {
                // Start acoustic and language context afresh at a natural pause.
                // The RNNT decoder otherwise carries the preceding language across it.
                tail = ""
                let segment = Transcriber.sanitize(try await streamingManager.finish())
                committed = Self.join(committed, segment, mergingReplaySeam: mayOverlapReplaySeam)
                try await streamingManager.reset()
                quietSamples = 0
                peakEnergy = 0
                utteranceActive = false
                segmentSamples = 0
                lastTokenTime = nil
                mayOverlapReplaySeam = false
                gaps.removeAll(keepingCapacity: true)
                lastCandidateStart = -LiveAudioChunkBuffer.packetSamples
            } else {
                try await streamingManager.processBufferedAudio()
                let tokens = await streamingManager.consumeTokenTimings()
                lastTokenTime = Self.lastWordTokenTime(in: tokens) ?? lastTokenTime
                gaps.removeAll { $0.isCovered(by: lastTokenTime) }
                let candidate = gaps.first { $0.isMature && $0.hasSustainedSpeech }
                gaps.removeAll(where: \.isMature)
                // No change to the transcript on packets without a token or a replay.
                if tokens.isEmpty, candidate == nil { continue }
                tail = await streamingManager.getPartialTranscript()
                if let candidate {
                    // The recognizer can stay silent across a rapid change
                    // of language. Start at the observed pause and replay
                    // only the uncovered speech through the same model.
                    let prefix = Transcriber.sanitize(tail)
                    if !prefix.isEmpty {
                        committed = Self.join(committed, prefix, mergingReplaySeam: mayOverlapReplaySeam)
                        mayOverlapReplaySeam = candidate.mayOverlap(with: lastTokenTime)
                        try await streamingManager.reset()
                        for packet in candidate.packets {
                            try Task.checkCancellation()
                            try await Self.append(packet, using: audio, to: streamingManager)
                        }
                        segmentSamples = candidate.sampleCount
                        gaps.removeAll(keepingCapacity: true)
                        lastCandidateStart = -LiveAudioChunkBuffer.packetSamples
                        try await streamingManager.processBufferedAudio()
                        lastTokenTime = Self.lastWordTokenTime(in: await streamingManager.consumeTokenTimings())
                        tail = await streamingManager.getPartialTranscript()
                    }
                }
            }
            let text = Self.join(committed, tail, mergingReplaySeam: mayOverlapReplaySeam)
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
            committed = Self.join(committed, tail, mergingReplaySeam: mayOverlapReplaySeam)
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

    private static func lastWordTokenTime(in timings: [TokenTiming]) -> Double? {
        timings.last { timing in timing.token.contains { $0.isLetter || $0.isNumber } }?.startTime
    }

    static func join(_ committed: String, _ tail: String, mergingReplaySeam: Bool) -> String {
        if committed.isEmpty { return tail }
        if tail.isEmpty { return committed }
        guard mergingReplaySeam else { return committed + " " + tail }

        func key(_ word: Substring) -> String {
            word.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let before = committed.split(whereSeparator: \.isWhitespace).suffix(2).map(key)
        let after = tail.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        let afterKeys = after.prefix(2).map(key)
        // A short timestamp margin admits the tail of the preceding word.
        // Remove an exact overlap only when the prior decoder reached the seam.
        for count in stride(from: min(before.count, afterKeys.count), to: 0, by: -1) {
            let leading = afterKeys.prefix(count)
            guard leading.allSatisfy({ !$0.isEmpty }), before.suffix(count).elementsEqual(leading) else { continue }
            let remainder = tail[after[count - 1].endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            return remainder.isEmpty ? committed : committed + " " + remainder
        }
        return committed + " " + tail
    }

    func unloadIfIdle(keepingStreamFor language: NemotronUnifiedLanguage?) {
        guard !Task.isCancelled, !streamingInUse, offlineUsers == 0,
              streamingLoad == nil, loadTask == nil, streamingManager != nil || manager != nil else { return }
        if manager != nil { unloadOffline() }
        if streamingLanguage != language { unloadStreaming() }
    }

    func unloadStreamingIfIdle() {
        guard !streamingInUse, streamingLoad?.cachedOnly != false else { return }
        unloadStreaming()
    }

    func unload() {
        unloadStreaming()
        unloadOffline()
    }

    func unloadStreaming() {
        streamingGeneration &+= 1
        streamingLoad?.task.cancel()
        streamingLoad = nil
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

/// A bounded checkpoint at a quiet packet. Wait for the model's 560 ms
/// look-ahead and for new voiced audio before classifying a gap as missed.
private struct StreamingSpeechGap {
    let start: Int
    private(set) var packets: [[Float]] = []
    private(set) var sampleCount = 0
    private var voicedSamples = 0

    init(start: Int) { self.start = start }

    var isMature: Bool { sampleCount >= 22_400 }
    var hasSustainedSpeech: Bool { voicedSamples >= 9_600 }

    static func quietOffset(in packet: [Float], threshold: Float) -> Int? {
        let half = packet.count / 2
        guard half > 0 else { return nil }
        let quietSquared = threshold * threshold
        if packet[..<half].reduce(0, { $0 + $1 * $1 }) < Float(half) * quietSquared { return 0 }
        if packet[half...].reduce(0, { $0 + $1 * $1 }) < Float(packet.count - half) * quietSquared { return half }
        return nil
    }

    mutating func append(_ packet: [Float], voiced: Bool) {
        packets.append(packet)
        sampleCount += packet.count
        if voiced { voicedSamples += packet.count }
    }

    func isCovered(by tokenStart: Double?) -> Bool {
        guard let tokenStart else { return false }
        // Tokens at the boundary can be the end of the preceding word.
        let seamMargin = 2 * LiveAudioChunkBuffer.packetSamples
        return tokenStart * MicRecorder.transcriptionSampleRate >= Double(start + seamMargin)
    }

    func mayOverlap(with tokenStart: Double?) -> Bool {
        guard let tokenStart else { return false }
        return tokenStart * MicRecorder.transcriptionSampleRate >= Double(start)
    }
}
