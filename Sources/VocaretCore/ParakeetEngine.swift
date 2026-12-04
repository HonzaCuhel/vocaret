import FluidAudio
import Foundation

/// NVIDIA Parakeet-TDT-0.6B-v3 via FluidAudio (Core ML, Neural Engine).
///
/// Automatically detects a supported language. Its hints filter scripts
/// and do not limit the model to particular languages.
public actor ParakeetEngine {
    public static let shared = ParakeetEngine()

    // NVIDIA Parakeet TDT v3 model card, synchronized with the pinned Core ML model.
    static let supportedLanguageCodes: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
        "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
    ]

    private var manager: AsrManager?
    private var loadTask: Task<AsrManager, Error>?
    private var modelGeneration = 0

    public var isReady: Bool { manager != nil }
    public static let modelFolderName = "parakeet-tdt-0.6b-v3"
    /// What a dictation record stores as its `model`.
    public static let modelLabel = "parakeet-tdt-0.6b-v3"

    private func ensureLoaded() async throws -> AsrManager {
        if let manager { return manager }
        let generation = modelGeneration
        if let loadTask {
            let manager = try await loadTask.value
            guard generation == modelGeneration else { throw CancellationError() }
            return manager
        }
        let task = Task<AsrManager, Error> {
            Log.info("Loading Parakeet TDT v3…")
            // FluidAudio materializes the repo as <parent>/<repo name> and checks
            // for existing files at exactly this path — any other name would
            // re-list the Hub on every load.
            let dir = SettingsStore.shared.modelsDir.appendingPathComponent(Self.modelFolderName, isDirectory: true)
            let models = try await AsrModels.downloadAndLoad(to: dir, version: .v3)
            try Task.checkCancellation()
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            try Task.checkCancellation()
            Log.info("Parakeet ready")
            return manager
        }
        loadTask = task
        defer {
            if generation == modelGeneration { loadTask = nil }
        }
        let m = try await task.value
        guard generation == modelGeneration else { throw CancellationError() }
        manager = m
        return m
    }

    public func preload() async { _ = try? await ensureLoaded() }

    public func unload() {
        modelGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        manager = nil
    }

    /// Transcribe one utterance chunk (16 kHz mono). Returns text + a
    /// confidence in 0…1 as reported by the decoder.
    public func transcribe(samples: [Float], language: String?) async throws -> (text: String, confidence: Float) {
        let manager = try await ensureLoaded()
        var state = try TdtDecoderState()
        // Parakeet is not language-conditioned; the hint only filters tokens of
        // other scripts (e.g. Cyrillic), so it is passed but not relied on.
        let hint: Language? = language.flatMap { Language(rawValue: $0) }
        let result = try await manager.transcribe(samples, decoderState: &state, language: hint)
        return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), result.confidence)
    }
}
