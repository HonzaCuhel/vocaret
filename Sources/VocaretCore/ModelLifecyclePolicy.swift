enum LocalModelTarget: Equatable, Sendable {
    case none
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
        default: .nemotron
        }
    }

    static func shouldPreloadOnLaunch(engine: String, keepLoaded: Bool, cachedStream: Bool) -> Bool {
        guard keepLoaded else { return false }
        switch preloadTarget(engine: engine) {
        case .parakeet: return true
        case .nemotron: return cachedStream
        case .none: return false
        }
    }

    static func keepsNemotronWarm(
        engine: String, compatibleLanguage: Bool, cached: Bool, keepLoaded: Bool
    ) -> Bool {
        guard compatibleLanguage else { return false }
        return engine == "nemotron" || (engine == "soniox" && cached && keepLoaded)
    }
}
