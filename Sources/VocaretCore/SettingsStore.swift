import Foundation

/// One explicit menu choice represents both persisted routes. Older offline
/// overrides must never enable cloud dictation on upgrade.
enum SpeechSelection: String {
    case nemotron, parakeet, soniox, localWithSonioxMeetings

    var dictationEngine: String { self == .localWithSonioxMeetings ? "nemotron" : rawValue }
    var meetingEngine: String { self == .localWithSonioxMeetings ? "soniox" : rawValue }
}

/// UserDefaults-backed app configuration. All keys have working defaults so the
/// app runs with zero configuration; the menu and `defaults write` can override.
public final class SettingsStore: @unchecked Sendable {
    public static let shared = SettingsStore()

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private enum Key {
        static let language = "language"
        static let dictationLanguage = "dictationLanguage"
        static let autoLanguages = "autoLanguages"
        static let dictationAutoLanguages = "dictationAutoLanguages"
        static let cleanDictation = "cleanDictation"
        static let dictationCleanupModel = "dictationCleanupModel"
        static let cleanMeetings = "cleanMeetings"
        static let keepRecordings = "keepRecordings"
        static let keepDictationHistory = "keepDictationHistory"
        static let liveInsertion = "liveInsertion"
        static let pushToTalk = "pushToTalk"
        static let meetingConsentAcknowledged = "meetingConsentAcknowledged"
        static let showHUD = "showHUD"
        static let hasShownWindow = "hasShownWindow"
        static let pauseMediaWhileRecording = "pauseMediaWhileRecording"
        static let appearance = "appearance"
        static let asrEngine = "asrEngine"
        static let offlineDictation = "offlineDictation"
        static let sonioxRegion = "sonioxRegion"
        static let uiLanguage = "uiLanguage"
        static let keepModelLoaded = "keepModelLoaded"
        static let dictationKeyCode = "dictationKeyCode"
        static let dictationModifiers = "dictationModifiers"
        static let meetingKeyCode = "meetingKeyCode"
        static let meetingModifiers = "meetingModifiers"
        static let llamaServerPath = "llamaServerPath"
        static let llmModelPath = "llmModelPath"
        static let llmPort = "llmPort"
    }

    // MARK: - Transcription

    /// "auto" (per-utterance detection) or an explicit language code.
    public var language: String {
        get { defaults.string(forKey: Key.language) ?? "auto" }
        set { defaults.set(newValue, forKey: Key.language) }
    }

    /// Dictation follows the saved speech preference until the user chooses a
    /// dictation language. Editing it does not change meeting transcription.
    var dictationLanguage: String {
        get { defaults.string(forKey: Key.dictationLanguage) ?? language }
        set { defaults.set(newValue, forKey: Key.dictationLanguage) }
    }

    func setMeetingLanguage(_ newLanguage: String) {
        let currentDictationLanguage = dictationLanguage
        if currentDictationLanguage != newLanguage { dictationLanguage = currentDictationLanguage }
        language = newLanguage
    }

    /// Explicit detection languages. Nemotron treats a single entry as a
    /// fixed language and detects automatically for multiple entries.
    public var autoLanguages: [String] {
        get { savedAutoLanguages ?? [] }
        set { savedAutoLanguages = newValue }
    }

    /// Soniox dictation distinguishes its inferred default from an explicit
    /// choice to detect all languages.
    var savedAutoLanguages: [String]? {
        get { defaults.stringArray(forKey: Key.autoLanguages) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.autoLanguages)
            } else {
                defaults.removeObject(forKey: Key.autoLanguages)
            }
        }
    }

    var dictationAutoLanguages: [String] {
        savedDictationAutoLanguages ?? []
    }

    var savedDictationAutoLanguages: [String]? {
        get {
            if defaults.string(forKey: Key.dictationAutoLanguages) == "system" { return nil }
            return defaults.stringArray(forKey: Key.dictationAutoLanguages) ?? savedAutoLanguages
        }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.dictationAutoLanguages)
            } else {
                defaults.set("system", forKey: Key.dictationAutoLanguages)
            }
        }
    }

    func setMeetingAutoLanguages(_ languages: [String]) {
        if defaults.object(forKey: Key.dictationAutoLanguages) == nil {
            savedDictationAutoLanguages = savedAutoLanguages
        }
        autoLanguages = languages
    }

    public var keepModelLoaded: Bool {
        get { boolValue(Key.keepModelLoaded, default: true) }
        set { defaults.set(newValue, forKey: Key.keepModelLoaded) }
    }

    // MARK: - Cleanup

    public var cleanDictation: Bool {
        get { boolValue(Key.cleanDictation, default: false) }
        set { defaults.set(newValue, forKey: Key.cleanDictation) }
    }

    /// "local" (Qwen through llama.cpp) or "gpt-5-nano" (OpenAI Responses
    /// API provider; retained legacy preference value). Dictation uses GPT-5.4 nano;
    /// meeting notes keep GPT-5 nano. Cleanup stays off until enabled.
    public var dictationCleanupModel: String {
        get {
            let value = defaults.string(forKey: Key.dictationCleanupModel)?.lowercased()
            return ["local", "gpt-5-nano"].contains(value) ? value! : "local"
        }
        set { defaults.set(newValue, forKey: Key.dictationCleanupModel) }
    }

    public var cleanMeetings: Bool {
        get { boolValue(Key.cleanMeetings, default: true) }
        set { defaults.set(newValue, forKey: Key.cleanMeetings) }
    }

    /// Append every dictation to ~/Library/Application Support/Vocaret/
    /// dictation-history.md so nothing is ever lost to a failed insertion.
    public var keepDictationHistory: Bool {
        get { boolValue(Key.keepDictationHistory, default: true) }
        set { defaults.set(newValue, forKey: Key.keepDictationHistory) }
    }

    var liveInsertion: Bool {
        get { defaults.bool(forKey: Key.liveInsertion) }
        set { defaults.set(newValue, forKey: Key.liveInsertion) }
    }

    /// Hold-to-talk: holding the dictation hotkey records, releasing it
    /// transcribes and inserts immediately. A quick tap still toggles, so both
    /// styles work without a mode switch.
    public var pushToTalk: Bool {
        get { boolValue(Key.pushToTalk, default: true) }
        set { defaults.set(newValue, forKey: Key.pushToTalk) }
    }

    /// Whether the user has seen the "recording other people has legal
    /// consequences" notice. Shown once, before the first meeting recording.
    public var meetingConsentAcknowledged: Bool {
        get { boolValue(Key.meetingConsentAcknowledged, default: false) }
        set { defaults.set(newValue, forKey: Key.meetingConsentAcknowledged) }
    }

    /// Nemotron or Parakeet on this Mac, or Soniox in the cloud.
    public var asrEngine: String {
        get {
            let value = defaults.string(forKey: Key.asrEngine)?.lowercased()
            switch value {
            case "parakeet": return "parakeet"
            case "soniox": return "soniox"
            // The retired Whisper setting resolves here as well.
            default: return "nemotron"
            }
        }
        set { defaults.set(newValue, forKey: Key.asrEngine) }
    }

    public var offlineDictation: Bool {
        get { boolValue(Key.offlineDictation, default: false) }
        set { defaults.set(newValue, forKey: Key.offlineDictation) }
    }

    var speechSelection: SpeechSelection {
        get {
            let engine = asrEngine
            if engine == "soniox", offlineDictation { return .localWithSonioxMeetings }
            return SpeechSelection(rawValue: engine) ?? .nemotron
        }
        set {
            // When leaving split mode for local-only, change the engine
            // before clearing the offline flag. Never transiently opt in.
            if newValue == .localWithSonioxMeetings { offlineDictation = true }
            asrEngine = newValue.meetingEngine
            if newValue != .localWithSonioxMeetings { offlineDictation = false }
        }
    }

    var dictationEngine: String { speechSelection.dictationEngine }

    /// Soniox processing region. EU is the privacy-preserving default for this
    /// Czech-first app; invalid externally-written values also resolve to EU.
    public var sonioxRegion: String {
        get { defaults.string(forKey: Key.sonioxRegion)?.lowercased() == "us" ? "us" : "eu" }
        set { defaults.set(newValue, forKey: Key.sonioxRegion) }
    }

    /// "system" | "light" | "dark"
    public var appearance: String {
        get { defaults.string(forKey: Key.appearance) ?? "system" }
        set { defaults.set(newValue, forKey: Key.appearance) }
    }

    /// UI language: "system" | "en" | "cs"
    public var uiLanguage: String {
        get { defaults.string(forKey: Key.uiLanguage) ?? "system" }
        set { defaults.set(newValue, forKey: Key.uiLanguage) }
    }

    /// Pause Spotify / Music while recording and resume afterwards.
    public var pauseMediaWhileRecording: Bool {
        get { boolValue(Key.pauseMediaWhileRecording, default: true) }
        set { defaults.set(newValue, forKey: Key.pauseMediaWhileRecording) }
    }

    public var hasShownWindow: Bool {
        get { boolValue(Key.hasShownWindow, default: false) }
        set { defaults.set(newValue, forKey: Key.hasShownWindow) }
    }

    /// The floating "Recording / Transcribing" pill.
    public var showHUD: Bool {
        get { boolValue(Key.showHUD, default: true) }
        set { defaults.set(newValue, forKey: Key.showHUD) }
    }

    /// Raw meeting audio contains other people's voices, so it is deleted once
    /// the transcript exists unless the user opts in to keeping it.
    public var keepRecordings: Bool {
        get { boolValue(Key.keepRecordings, default: false) }
        set { defaults.set(newValue, forKey: Key.keepRecordings) }
    }

    // MARK: - Hotkeys (Carbon key codes + Carbon modifier masks)

    /// Defaults: dictation ⌃⌥D, meeting ⌃⌥M.
    /// (Not ⌃⌥Space: on Macs with several keyboard layouts — e.g. U.S. + Czech —
    /// that is macOS's own "Select next source in Input menu" shortcut.)
    /// Carbon masks: cmd 0x100, shift 0x200, option 0x800, control 0x1000.
    public var dictationKeyCode: UInt32 {
        get { uint32Value(Key.dictationKeyCode, default: ShortcutTarget.dictation.defaultChord.keyCode) }
        set { defaults.set(Int(newValue), forKey: Key.dictationKeyCode) }
    }

    public var dictationHotkeyLabel: String {
        HotkeyManager.describe(keyCode: dictationKeyCode, modifiers: dictationModifiers)
    }

    public var meetingHotkeyLabel: String {
        HotkeyManager.describe(keyCode: meetingKeyCode, modifiers: meetingModifiers)
    }

    public var dictationModifiers: UInt32 {
        get { uint32Value(Key.dictationModifiers, default: ShortcutTarget.dictation.defaultChord.modifiers) }
        set { defaults.set(Int(newValue), forKey: Key.dictationModifiers) }
    }

    public var meetingKeyCode: UInt32 {
        get { uint32Value(Key.meetingKeyCode, default: ShortcutTarget.meeting.defaultChord.keyCode) }
        set { defaults.set(Int(newValue), forKey: Key.meetingKeyCode) }
    }

    public var meetingModifiers: UInt32 {
        get { uint32Value(Key.meetingModifiers, default: ShortcutTarget.meeting.defaultChord.modifiers) }
        set { defaults.set(Int(newValue), forKey: Key.meetingModifiers) }
    }

    func shortcut(for target: ShortcutTarget) -> ShortcutChord {
        switch target {
        case .dictation: return ShortcutChord(keyCode: dictationKeyCode, modifiers: dictationModifiers)
        case .meeting: return ShortcutChord(keyCode: meetingKeyCode, modifiers: meetingModifiers)
        }
    }

    func setShortcut(_ chord: ShortcutChord, for target: ShortcutTarget) {
        switch target {
        case .dictation:
            dictationKeyCode = chord.keyCode
            dictationModifiers = chord.modifiers
        case .meeting:
            meetingKeyCode = chord.keyCode
            meetingModifiers = chord.modifiers
        }
    }

    // MARK: - LLM

    public var llamaServerPath: String? {
        get { defaults.string(forKey: Key.llamaServerPath) }
        set { defaults.set(newValue, forKey: Key.llamaServerPath) }
    }

    public var llmModelPath: String? {
        get { defaults.string(forKey: Key.llmModelPath) }
        set { defaults.set(newValue, forKey: Key.llmModelPath) }
    }

    public var llmPort: Int {
        get {
            let value = defaults.integer(forKey: Key.llmPort)
            return value == 0 ? 8765 : value
        }
        set { defaults.set(newValue, forKey: Key.llmPort) }
    }

    // MARK: - Directories

    public var appSupportDir: URL {
        createdDirectory(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Vocaret", isDirectory: true)
        )
    }

    public var modelsDir: URL {
        createdDirectory(appSupportDir.appendingPathComponent("Models", isDirectory: true))
    }

    public var meetingsDir: URL {
        createdDirectory(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Vocaret/Meetings", isDirectory: true)
        )
    }

    public var recordingsDir: URL {
        createdDirectory(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Vocaret/Recordings", isDirectory: true)
        )
    }

    // MARK: - Helpers

    private func boolValue(_ key: String, default defaultValue: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? defaultValue : defaults.bool(forKey: key)
    }

    private func uint32Value(_ key: String, default defaultValue: UInt32) -> UInt32 {
        defaults.object(forKey: key) == nil ? defaultValue : UInt32(truncatingIfNeeded: defaults.integer(forKey: key))
    }

    private func createdDirectory(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
