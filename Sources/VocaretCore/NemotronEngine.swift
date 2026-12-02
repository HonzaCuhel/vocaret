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
    private var generation = 0

    /// An explicit list of multiple languages is a hard restriction. Nemotron's
    /// automatic prompt cannot enforce that list, so keep it on Whisper.
    static func language(selected: String, allowed: [String]) -> NemotronUnifiedLanguage? {
        if selected != "auto" { return NemotronUnifiedLanguage(rawValue: selected) }
        switch allowed.count {
        case 0: return .auto
        case 1: return NemotronUnifiedLanguage(rawValue: allowed[0])
        default: return nil
        }
    }

    static func hasCachedModel(in modelsDirectory: URL) -> Bool {
        let directory = modelsDirectory.appendingPathComponent("nemotron-labs-unified-asr/coreml")
        return [
            "nemotron_unified_encoder_int8.mlmodelc/model.mil",
            "nemotron_unified_decoder.mlmodelc/model.mil",
            "nemotron_unified_joint_decision_single_step.mlmodelc/model.mil",
            "vocab.json"
        ].allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    func isReady(language: NemotronUnifiedLanguage) -> Bool {
        manager != nil && loadedLanguage == language
    }

    func prepare(language: NemotronUnifiedLanguage) async {
        _ = try? await ensureLoaded(language: language)
    }

    func transcribe(samples: [Float], language: NemotronUnifiedLanguage) async throws -> String {
        let model = try await ensureLoaded(language: language)
        try Task.checkCancellation()
        return try await model.transcribe(samples)
    }

    func unload() {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        manager = nil
        loadedLanguage = nil
    }

    private func ensureLoaded(language: NemotronUnifiedLanguage) async throws -> UnifiedAsrManager {
        if loadedLanguage != language { unload() }
        if let manager { return manager }
        let owner = generation
        if let loadTask {
            let loaded = try await loadTask.value
            guard owner == generation else { throw CancellationError() }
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
        defer { if owner == generation { loadTask = nil } }
        let loaded = try await task.value
        guard owner == generation else { throw CancellationError() }
        manager = loaded
        return loaded
    }
}
