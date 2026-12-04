import AppKit
import Carbon.HIToolbox

struct ShortcutChord: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32

    static let primaryModifiers = UInt32(cmdKey | controlKey | optionKey)

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init(event: NSEvent) {
        var modifiers: UInt32 = 0
        if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
        if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        self.init(keyCode: UInt32(event.keyCode), modifiers: modifiers)
    }

    var label: String { HotkeyManager.describe(keyCode: keyCode, modifiers: modifiers) }
    var canRecord: Bool { modifiers & Self.primaryModifiers != 0 }

    /// The system advertises enabled system-wide shortcuts separately from
    /// the shortcuts registered by apps. Carbon registration checks the latter.
    var isSystemShortcut: Bool {
        var hotKeys: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&hotKeys) == noErr,
              let entries = hotKeys?.takeRetainedValue() as? [[String: NSNumber]] else { return false }
        return entries.contains { row in
            row["kHISymbolicHotKeyEnabled"]?.boolValue == true
                && row["kHISymbolicHotKeyCode"]?.uint32Value == keyCode
                && row["kHISymbolicHotKeyModifiers"]?.uint32Value == modifiers
        }
    }

    /// Preserve standard macOS editing and window commands in other apps.
    var isStandardCommand: Bool {
        let key = HotkeyManager.keyName(keyCode)
        switch modifiers {
        case UInt32(cmdKey): return ["A", "C", "F", "H", "M", "N", "O", "P", "Q", "S", "V", "W", "X", "Z", ","].contains(key)
        case UInt32(cmdKey | shiftKey): return key == "Z"
        default: return false
        }
    }
}

enum ShortcutTarget: CaseIterable {
    case dictation, meeting

    var id: UInt32 { self == .dictation ? HotkeyID.dictation : HotkeyID.meeting }
    var other: Self { self == .dictation ? .meeting : .dictation }

    var defaultChord: ShortcutChord {
        let key = self == .dictation ? kVK_ANSI_D : kVK_ANSI_M
        return ShortcutChord(keyCode: UInt32(key), modifiers: UInt32(controlKey | optionKey))
    }
}

enum ShortcutChangeError: LocalizedError {
    case captureActive, alreadyUsed, systemCommand, registrationFailed

    var errorDescription: String? {
        switch self {
        case .captureActive: return L("Finish the current recording before changing a shortcut.")
        case .alreadyUsed: return L("Vocaret already uses this shortcut for another action.")
        case .systemCommand: return L("This shortcut is reserved for a macOS command.")
        case .registrationFailed: return L("This shortcut is unavailable. Try a different combination.")
        }
    }
}
