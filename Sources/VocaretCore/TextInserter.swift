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

    static func captureTargetWhenReady() -> Task<TextInsertionTarget?, Never> {
        let inputAtStart = focusInputCounts()
        let initial = captureTarget()
        return Task {
            guard let initial, initial.element == nil,
                  Permissions.accessibilityGranted(promptIfNeeded: false) else { return initial }
            var resolved: TextInsertionTarget?
            _ = await waitUntil(timeout: .milliseconds(600)) {
                guard focusInputCounts() == inputAtStart, let candidate = captureTarget(),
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

    static func captureTarget() -> TextInsertionTarget? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = frontmost.processIdentifier
        var element: AXUIElement?
        if Permissions.accessibilityGranted(promptIfNeeded: false) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.12)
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
        return TextInsertionTarget(pid: pid, element: element, appName: frontmost.localizedName ?? "another app")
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
        guard let target, let current, target.stillMatches(current) else {
            return copyAfterFocusChange(text, current: current)
        }

        // 1. Direct AX insertion avoids touching the clipboard. Some web
        // editors acknowledge AX writes before applying them, or ignore them.
        if let element = current.element {
            let selection = selectedRange(in: element)
            if insertViaAccessibility(text, in: element) {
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
                let after = selectedRange(in: element)
                if after?.location != selection?.location || after?.length != selection?.length {
                    copyToClipboard(text)
                    return .pasteUnconfirmed
                }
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
        let saved = snapshot(of: pasteboard)
        let currentAfterSnapshot = captureTarget()
        guard let currentAfterSnapshot, target.stillMatches(currentAfterSnapshot),
              let field = currentAfterSnapshot.element else {
            return copyAfterFocusChange(text, current: currentAfterSnapshot)
        }
        let selection = selectedRange(in: field)
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString(text, forType: .string)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            copyToClipboard(text)
            return .pasteUnconfirmed
        }
        let generation = pasteboard.changeCount
        let didPaste: Bool
        if postCmdV(to: target.pid), let selection {
            didPaste = await waitUntil(timeout: .milliseconds(800)) {
                pasteMatches(text, startingAt: selection.location, in: field)
            }
        } else {
            didPaste = false
        }
        guard didPaste else {
            if pasteboard.changeCount == generation { copyToClipboard(text) }
            Log.warn("Dictation paste unconfirmed; kept the transcript available")
            return Task.isCancelled ? .cancelled : .pasteUnconfirmed
        }
        // Keep the payload available briefly for readers requesting multiple
        // types. A newer user copy always wins over clipboard restoration.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard pasteboard.changeCount == generation else { return }
            restore(saved, to: pasteboard)
        }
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
        var range = CFRange(location: start, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return false }
        var value: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
            parameter, &value) == .success {
            return (value as? String) == text
        }
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let fieldText = value as? NSString, current.location <= fieldText.length else { return false }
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
