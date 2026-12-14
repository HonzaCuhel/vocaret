import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// What happened to a transcript. The caller must tell the user — a transcript
/// that silently goes nowhere is the worst failure this app can have.
public enum InsertOutcome: Equatable {
    /// Written straight into the focused field via the Accessibility API.
    case insertedViaAccessibility
    /// Put on the clipboard and ⌘V synthesized into the target app.
    case pastedViaClipboard
    /// Accessibility permission missing — text is on the clipboard only.
    case noAccessibility
    /// The user switched apps between speaking and the transcript being ready;
    /// text is on the clipboard rather than pasted into the wrong window.
    case targetChanged(String)
    /// Clipboard fallback for a shortcut whose modifier keys are still held.
    case modifiersHeld
    /// Could not verify text in the original field after requesting a paste.
    case pasteUnconfirmed
    /// The dictation was canceled while waiting to paste.
    case cancelled

    public var didInsert: Bool {
        self == .insertedViaAccessibility || self == .pastedViaClipboard
    }
}

// The remote AX handle is immutable and used only by the main-actor inserter.
struct TextInsertionTarget: @unchecked Sendable {
    let pid: pid_t
    let element: AXUIElement?
    let appName: String
    var selection: NSRange?
    var characterCount: Int?

    func stillMatches(_ current: TextInsertionTarget) -> Bool {
        guard pid == current.pid, let element, let currentElement = current.element else { return false }
        return CFEqual(element, currentElement)
    }
}

/// Inserts text at the current keyboard caret of the target app, Wispr-Flow
/// style. Prefers the Accessibility API (no clipboard involvement); falls back
/// to clipboard + synthesized ⌘V for apps without an AX text element.
@MainActor
public enum TextInserter {

    @discardableResult
    public static func insert(_ text: String, targetPID: pid_t? = nil) async -> InsertOutcome {
        let current = captureTarget()
        let target = targetPID == nil || targetPID == current?.pid ? current : nil
        return await insert(text, into: target)
    }

    static func captureTargetWhenReady(after cleanup: Task<Void, Never>? = nil) -> Task<TextInsertionTarget?, Never> {
        let inputAtStart = focusInputCounts()
        let initial = captureTarget(anchored: true)
        return Task {
            guard let initial, Permissions.accessibilityGranted(promptIfNeeded: false) else { return initial }
            if let cleanup {
                await cleanup.value
                guard !Task.isCancelled, focusInputCounts() == inputAtStart,
                      let current = captureTarget(anchored: true), initial.stillMatches(current) else { return nil }
                return current
            }
            guard initial.element == nil else { return initial }
            var resolved: TextInsertionTarget?
            _ = await waitUntil(timeout: .milliseconds(600)) {
                guard focusInputCounts() == inputAtStart, let candidate = captureTarget(anchored: true),
                      candidate.pid == initial.pid else { return true }
                guard candidate.element != nil else { return false }
                resolved = candidate
                return true
            }
            return resolved ?? initial
        }
    }

    private static func focusInputCounts() -> [UInt32] {
        [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].map {
            CGEventSource.counterForEventType(.hidSystemState, eventType: $0)
        }
    }

    static func captureTarget(anchored: Bool = false) -> TextInsertionTarget? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = frontmost.processIdentifier
        var element: AXUIElement?
        if Permissions.accessibilityGranted(promptIfNeeded: false) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.12)
            if anchored, usesChromium(pid) {
                for key in ["AXManualAccessibility", "AXEnhancedUserInterface"] where settable(key, on: app) {
                    if AXUIElementSetAttributeValue(app, key as CFString, kCFBooleanTrue) == .success { break }
                }
            }
            // Reading the application role lets Chromium initialize its
            // basic web accessibility tree before asking for focused content.
            var role: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
            element = focusedElement(in: app, pid: pid)
            if element == nil {
                let system = AXUIElementCreateSystemWide()
                AXUIElementSetMessagingTimeout(system, 0.12)
                element = focusedElement(in: system, pid: pid)
            }
            if let element { AXUIElementSetMessagingTimeout(element, 0.12) }
        }
        var target = TextInsertionTarget(pid: pid, element: element, appName: frontmost.localizedName ?? "another app")
        if anchored, let element, !isProtected(element) {
            target.selection = selectedRange(in: element).map { NSRange(location: $0.location, length: $0.length) }
            target.characterCount = attribute(element, kAXNumberOfCharactersAttribute) as? Int
        }
        return target
    }

    @discardableResult
    static func insert(_ text: String, into target: TextInsertionTarget?) async -> InsertOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard Permissions.accessibilityGranted(promptIfNeeded: false) else {
            copyToClipboard(text)
            Log.warn("Accessibility not granted; transcript left on clipboard")
            return .noAccessibility
        }

        let current = captureTarget()
        if let field = target?.element, isProtected(field) { return .pasteUnconfirmed }
        guard let target, let current, target.stillMatches(current) else {
            return copyAfterFocusChange(text, current: current)
        }

        if let element = current.element {
            guard !isProtected(element) else { return .pasteUnconfirmed }
            guard anchorMatches(target, element) else { return copyAfterFocusChange(text, current: current) }
        }

        // 1. Direct AX insertion avoids touching the clipboard. Some web
        // editors acknowledge AX writes before applying them, or ignore them.
        if let element = current.element {
            let selection = selectedRange(in: element)
            if !usesChromium(target.pid), insertViaAccessibility(text, in: element) {
                let inserted: Bool
                if let selection {
                    inserted = await waitUntil(timeout: .milliseconds(180)) {
                        pasteMatches(text, startingAt: selection.location, in: element)
                    }
                } else {
                    inserted = true
                }
                guard !Task.isCancelled else { return .cancelled }
                if inserted {
                    Log.info("Inserted via Accessibility API")
                    return .insertedViaAccessibility
                }
                // A successful write can be applied late. Retrying with
                // Cmd-V could duplicate the entire dictation.
                return .pasteUnconfirmed
            }
        }

        // Physical modifiers only matter for the synthesized paste shortcut.
        let modifiersReleased = await waitUntil(timeout: .milliseconds(1_500)) {
            !watchedModifiers.contains { CGEventSource.keyState(.combinedSessionState, key: $0) }
        }
        guard !Task.isCancelled else { return .cancelled }
        let latest = captureTarget()
        guard let latest, target.stillMatches(latest) else {
            return copyAfterFocusChange(text, current: latest)
        }
        guard modifiersReleased else {
            copyToClipboard(text)
            Log.warn("Shortcut modifiers still held; transcript left on clipboard")
            return .modifiersHeld
        }

        // 2. Fallback: clipboard + ⌘V (Electron, Chrome, terminals…).
        let pasteboard = NSPasteboard.general
        let previousGeneration = pasteboard.changeCount
        let saved = snapshot(of: pasteboard)
        let currentAfterSnapshot = captureTarget()
        guard let currentAfterSnapshot, target.stillMatches(currentAfterSnapshot),
              let field = currentAfterSnapshot.element, !isProtected(field),
              anchorMatches(target, field) else {
            return copyAfterFocusChange(text, current: currentAfterSnapshot)
        }
        let selection = selectedRange(in: field)
        guard !Task.isCancelled, previousGeneration == pasteboard.changeCount else { return .pasteUnconfirmed }
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString(text, forType: .string)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            restore(saved, to: pasteboard)
            return .pasteUnconfirmed
        }
        let generation = pasteboard.changeCount
        guard let focused = captureTarget(), target.stillMatches(focused), anchorMatches(target, field),
              pasteboard.changeCount == generation, postCmdV(to: target.pid) else {
            if pasteboard.changeCount == generation { restore(saved, to: pasteboard) }
            return .pasteUnconfirmed
        }
        // Once Cmd-V is in flight, a slow editor might still read the payload.
        // Restore only after confirmation, never on timeout or cancellation.
        guard let selection, await waitUntil(timeout: .milliseconds(800), {
            pasteMatches(text, startingAt: selection.location, in: field)
        }) else {
            Log.warn("Dictation paste unconfirmed; kept the transcript available")
            return Task.isCancelled ? .cancelled : .pasteUnconfirmed
        }
        // The editor has consumed the text. A newer copy always wins.
        if pasteboard.changeCount == generation { restore(saved, to: pasteboard) }
        Log.info("Dictation pasted into the original text field")
        return .pastedViaClipboard
    }

    private static func focusedElement(in source: AXUIElement, pid: pid_t) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(source, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == pid else { return nil }
        return element
    }

    private static func selectedRange(in element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        return range
    }

    private static func pasteMatches(_ text: String, startingAt start: Int, in element: AXUIElement) -> Bool {
        let length = text.utf16.count
        guard let current = selectedRange(in: element), current.length == 0,
              current.location >= start, current.location - start == length else { return false }
        return textMatches(text, startingAt: start, in: element)
    }

    private static func textMatches(_ text: String, startingAt start: Int, in element: AXUIElement) -> Bool {
        let length = text.utf16.count
        guard length > 0 else { return true }
        var range = CFRange(location: start, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return false }
        var value: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
            parameter, &value) == .success {
            if (value as? String)?.utf16.elementsEqual(text.utf16) == true { return true }
        }
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let fieldText = value as? NSString, start <= fieldText.length - length else { return false }
        return fieldText.substring(with: NSRange(location: start, length: length)) == text
    }

    private static func copyAfterFocusChange(_ text: String, current: TextInsertionTarget?) -> InsertOutcome {
        copyToClipboard(text)
        Log.warn("Dictation focus changed; transcript left on clipboard")
        return .targetChanged(current?.appName ?? "another app")
    }

    private static func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Sets the focused element's selected text, which inserts at the caret
    /// (replacing any selection). Returns false when there is no focused text
    /// element or the app does not support the attribute.
    private static func insertViaAccessibility(_ text: String, in element: AXUIElement) -> Bool {
        // Only touch elements that actually hold editable text.
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(
            element, kAXSelectedTextAttribute as CFString, &settable
        ) == .success, settable.boolValue else { return false }

        return AXUIElementSetAttributeValue(
            element, kAXSelectedTextAttribute as CFString, text as CFTypeRef
        ) == .success
    }

    private static let watchedModifiers = [
        CGKeyCode(kVK_Control), CGKeyCode(kVK_RightControl),
        CGKeyCode(kVK_Option), CGKeyCode(kVK_RightOption),
        CGKeyCode(kVK_Shift), CGKeyCode(kVK_RightShift),
        CGKeyCode(kVK_Command), CGKeyCode(kVK_RightCommand),
    ]

    static func waitUntil(timeout: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled {
            if condition() { return true }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            do { try await Task.sleep(for: min(.milliseconds(30), remaining)) }
            catch { return false }
        }
        return false
    }

    private static func postCmdV(to pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        let vKey = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false) else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.postToPid(pid)
        keyUp.postToPid(pid)
        return true
    }

    // MARK: - Clipboard preservation

    private struct SavedItem {
        var data: [NSPasteboard.PasteboardType: Data]
    }

    private static func snapshot(of pasteboard: NSPasteboard) -> [SavedItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var data: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let itemData = item.data(forType: type) {
                    data[type] = itemData
                }
            }
            return SavedItem(data: data)
        }
    }

    private static func restore(_ saved: [SavedItem], to pasteboard: NSPasteboard) {
        // Always drop the transcript first: an empty snapshot means "the
        // clipboard was empty", not "leave the transcript sitting there".
        pasteboard.clearContents()
        guard !saved.isEmpty else { return }
        let items = saved.map { savedItem -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in savedItem.data {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }
}

extension TextInserter {
    private static func attribute(_ field: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func settable(_ name: String, on element: AXUIElement) -> Bool {
        var writable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &writable) == .success && writable.boolValue
    }

    private static func isProtected(_ field: AXUIElement) -> Bool {
        attribute(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
            || attribute(field, "AXProtectedContent") as? Bool == true
    }

    private static func anchorMatches(_ target: TextInsertionTarget, _ element: AXUIElement) -> Bool {
        if let range = target.selection {
            guard let current = selectedRange(in: element),
                  current.location == range.location, current.length == range.length else { return false }
        }
        if let count = target.characterCount {
            return attribute(element, kAXNumberOfCharactersAttribute) as? Int == count
        }
        return true
    }

    private static func usesChromium(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        let id = app.bundleIdentifier ?? ""
        if ["com.brave.Browser", "com.google.Chrome", "com.microsoft.edgemac", "org.chromium.Chromium",
            "company.thebrowser.Browser"].contains(id) { return true }
        guard let url = app.bundleURL else { return false }
        let framework = id == "com.openai.codex" ? "Codex Framework" : "Electron Framework"
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Frameworks/\(framework).framework").path)
    }

    static func liveField(for target: TextInsertionTarget) -> (any LiveTextField)? {
        guard let field = target.element, let range = target.selection, range.length == 0,
              let count = target.characterCount, range.location <= count,
              let role = attribute(field, kAXRoleAttribute) as? String,
              role == kAXTextAreaRole || role == kAXTextFieldRole,
              !isProtected(field), settable(kAXSelectedTextRangeAttribute, on: field),
              settable(kAXSelectedTextAttribute, on: field) else { return nil }
        return Editor(target: target, field: field, start: range.location, originalCount: count,
                      chromium: usesChromium(target.pid))
    }

    private struct Editor: LiveTextField {
        let target: TextInsertionTarget
        let field: AXUIElement
        let start: Int
        let originalCount: Int
        let chromium: Bool

        private func focused() -> Bool {
            guard let current = captureTarget(), target.stillMatches(current) else { return false }
            return !isProtected(field)
        }

        private func owns(_ text: String) -> Bool {
            focused() && attribute(field, kAXNumberOfCharactersAttribute) as? Int == originalCount + text.utf16.count
                && pasteMatches(text, startingAt: start, in: field)
        }

        func replace(_ previous: String, with text: String) async -> Bool {
            guard owns(previous) else { return false }
            let edit = DictationEdit(start: start, previous: previous, text: text)
            if edit.range.length == 0, edit.replacement.isEmpty { return true }
            if chromium, edit.replacement.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
                return false
            }
            if edit.range.length > 0 {
                var range = CFRange(location: edit.range.location, length: edit.range.length)
                guard let value = AXValueCreate(.cfRange, &range),
                      AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success,
                      await waitUntil(timeout: .milliseconds(150), {
                          guard let current = selectedRange(in: field) else { return false }
                          return current.location == range.location && current.length == range.length
                      }),
                      focused(), attribute(field, kAXNumberOfCharactersAttribute) as? Int == originalCount + previous.utf16.count,
                      textMatches(previous, startingAt: start, in: field) else { return false }
            }
            guard focused(), let selected = selectedRange(in: field),
                  selected.location == edit.range.location, selected.length == edit.range.length else { return false }
            if chromium {
                // Chromium can acknowledge an AXSelectedText write without
                // applying it. Send the entire edit as one Unicode event so
                // an input handler moving focus cannot split it across fields.
                guard sendUnicode(edit.replacement, to: target.pid) else { return false }
            } else {
                guard insertViaAccessibility(edit.replacement, in: field) else { return false }
            }
            return await waitUntil(timeout: .milliseconds(240)) { owns(text) }
        }
    }

    private static func sendUnicode(_ text: String, to pid: pid_t) -> Bool {
        let key = text.isEmpty ? CGKeyCode(kVK_Delete) : CGKeyCode(0xFF)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { return false }
        let units = Array(text.utf16)
        for event in [down, up] {
            event.flags = []
            if !units.isEmpty {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(pid)
        }
        return true
    }
}
