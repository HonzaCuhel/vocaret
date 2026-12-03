enum LocalModelTarget: Equatable, Sendable {
    case none
    case whisper
    case parakeet
    case nemotron
}

enum ModelLifecyclePolicy {
    static func shouldApplySelection(requestedEngine: String, currentEngine: String) -> Bool {
        requestedEngine == currentEngine
    }

    static func shouldUnloadCloudFallback(
        startingGeneration: Int,
        currentGeneration: Int,
        currentEngine: String
    ) -> Bool {
        startingGeneration == currentGeneration && currentEngine == "soniox"
    }

    static func preloadTarget(engine: String) -> LocalModelTarget {
        switch engine.lowercased() {
        case "soniox": .none
        case "parakeet": .parakeet
        case "nemotron": .nemotron
        default: .whisper
        }
    }

    static func shouldPreloadOnLaunch(engine: String, keepLoaded: Bool) -> Bool {
        guard keepLoaded else { return false }
        switch preloadTarget(engine: engine) {
        case .whisper, .parakeet: return true
        case .none, .nemotron: return false
        }
    }

    static func keepsNemotronWarm(
        engine: String, compatibleLanguage: Bool, cached: Bool, keepLoaded: Bool
    ) -> Bool {
        guard compatibleLanguage else { return false }
        return engine == "nemotron" || (engine == "soniox" && cached && keepLoaded)
    }
}
