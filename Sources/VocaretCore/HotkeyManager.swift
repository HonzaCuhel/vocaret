import AppKit
import Carbon.HIToolbox
import Foundation

public enum HotkeyError: Error, LocalizedError {
    case registrationFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .registrationFailed(let status):
            return "Hotkey registration failed (OSStatus \(status)) — is the combination taken by another app?"
        }
    }
}

public enum HotkeyID {
    public static let dictation: UInt32 = 1
    public static let meeting: UInt32 = 2
    public static let cancel: UInt32 = 3
}

/// One logical press per physical hold, shared by Carbon and release watchers.
struct HotkeyPressState {
    private var pressedAt: TimeInterval?
    private var lastObservedDown: TimeInterval?
    private var firstObservedUp: TimeInterval?

    var isPressed: Bool { pressedAt != nil }

    mutating func press(keyIsDown: Bool, at time: TimeInterval) -> Bool {
        guard !isPressed else { return false }
        pressedAt = time
        lastObservedDown = keyIsDown ? time : nil
        firstObservedUp = nil
        return true
    }

    mutating func release(at time: TimeInterval) -> Bool {
        guard let pressedAt, time >= pressedAt else { return false }
        self = HotkeyPressState()
        return true
    }

    mutating func carbonRelease(keyIsDown: Bool, at time: TimeInterval) -> TimeInterval? {
        guard let pressedAt, time >= pressedAt, !keyIsDown else { return nil }
        // Carbon can report a modifier coming up before the trigger. The
        // trigger being up now confirms a release, and the later of these
        // timestamps is still a conservative lower bound on the hold.
        let earliestRelease = max(time, lastObservedDown ?? time)
        return release(at: earliestRelease) ? earliestRelease : nil
    }

    mutating func releaseBeforeNewPress(at time: TimeInterval) -> TimeInterval? {
        guard let firstObservedUp, time >= firstObservedUp, let lastObservedDown else { return nil }
        return release(at: lastObservedDown) ? lastObservedDown : nil
    }

    mutating func poll(keyIsDown: Bool, at time: TimeInterval) -> TimeInterval? {
        guard isPressed else { return nil }
        if keyIsDown {
            lastObservedDown = time
            firstObservedUp = nil
            return nil
        }
        guard let lastObservedDown else { return nil }
        guard firstObservedUp != nil else {
            firstObservedUp = time
            return nil
        }
        // The release occurred after the last known down sample. Using this
        // lower bound prevents polling delay from turning a tap into a hold.
        return release(at: lastObservedDown) ? lastObservedDown : nil
    }
}

/// Global hotkeys via Carbon — the one API that needs no Accessibility or
/// Input Monitoring permission, and swallows the keystroke system-wide.
public final class HotkeyManager {
    public static let shared = HotkeyManager()

    private var handlers: [UInt32: (TimeInterval) -> Void] = [:]
    private var releaseHandlers: [UInt32: (TimeInterval) -> Void] = [:]
    private struct Registration {
        let ref: EventHotKeyRef
        let signature: OSType
        let chord: ShortcutChord
    }

    private static let eventSignature: OSType = 0x5643_5254 // 'VCRT'
    private var registrations: [UInt32: Registration] = [:]
    private var nextSignature = eventSignature + 1
    var shortcutRecorder: (owner: UUID, record: (ShortcutChord) -> Bool, cancel: () -> Void)?
    private var pressStates: [UInt32: HotkeyPressState] = [:]
    private var recordedPresses: Set<UInt32> = []
    private var physicalReleaseTimer: DispatchSourceTimer?
    private var eventHandlerInstalled = false

    private init() {}

    /// - Parameter onRelease: called when the chord is released. Supplying it
    ///   enables push-to-talk (hold to record, release to insert).
    public func register(
        id: UInt32,
        keyCode: UInt32,
        modifiers: UInt32,
        handler: @escaping () -> Void,
        onRelease: (() -> Void)? = nil
    ) throws {
        try registerTimed(id: id, keyCode: keyCode, modifiers: modifiers, handler: { _ in handler() },
            onRelease: onRelease.map { callback in { _ in callback() } })
    }

    func registerTimed(
        id: UInt32,
        keyCode: UInt32,
        modifiers: UInt32,
        handler: @escaping (TimeInterval) -> Void,
        onRelease: ((TimeInterval) -> Void)? = nil
    ) throws {
        installEventHandlerIfNeeded()
        let chord = ShortcutChord(keyCode: keyCode, modifiers: modifiers)
        if registrations[id]?.chord == chord {
            handlers[id] = handler
            releaseHandlers[id] = onRelease
            return
        }

        // The new chord is registered first. A conflict leaves the previous
        // shortcut and its release handler intact.
        let signature: OSType
        if registrations[id] == nil {
            signature = Self.eventSignature
        } else {
            signature = nextSignature
            nextSignature &+= 1
        }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetEventDispatcherTarget(),
                                         UInt32(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            throw HotkeyError.registrationFailed(status)
        }
        unregister(id: id)
        registrations[id] = Registration(ref: ref, signature: signature, chord: chord)
        handlers[id] = handler
        releaseHandlers[id] = onRelease
        pressStates[id] = HotkeyPressState()
    }

    public func unregister(id: UInt32) {
        if let previous = registrations.removeValue(forKey: id) {
            UnregisterEventHotKey(previous.ref)
        }
        handlers.removeValue(forKey: id)
        releaseHandlers.removeValue(forKey: id)
        pressStates.removeValue(forKey: id)
        recordedPresses.remove(id)
        if watchedID == id { endReleaseWatch() }
        stopPhysicalReleaseTimerIfIdle()
    }

    private func fire(id: UInt32, signature: OSType, released: Bool, at time: TimeInterval) {
        guard let registration = registrations[id], registration.signature == signature else { return }
        let keyCode = registration.chord.keyCode
        let keyIsDown = Self.isKeyDown(keyCode)
        if released {
            guard let releasedAt = pressStates[id]?.carbonRelease(keyIsDown: keyIsDown, at: time) else { return }
            deliverRelease(id: id, at: releasedAt)
        } else {
            // A second real Carbon press can confirm an observed up sample
            // before the polling timer gets its second confirmation.
            if let releasedAt = pressStates[id]?.releaseBeforeNewPress(at: time) {
                deliverRelease(id: id, at: releasedAt)
            }
            guard registrations[id]?.signature == signature else { return }
            guard pressStates[id]?.press(keyIsDown: keyIsDown, at: time) == true else { return }
            startPhysicalReleaseTimerIfNeeded()
            if (id == HotkeyID.dictation || id == HotkeyID.meeting),
               shortcutRecorder?.record(registration.chord) == true {
                recordedPresses.insert(id)
                return
            }
            if releaseHandlers[id] != nil { beginReleaseWatch(id: id, keyCode: keyCode) }
            handlers[id]?(time)
        }
    }

    private static func isKeyDown(_ keyCode: UInt32) -> Bool {
        guard let key = CGKeyCode(exactly: keyCode) else { return false }
        return CGEventSource.keyState(.hidSystemState, key: key)
            || CGEventSource.keyState(.combinedSessionState, key: key)
    }

    private func startPhysicalReleaseTimerIfNeeded() {
        guard physicalReleaseTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let time = GetCurrentEventTime()
            for id in Array(self.pressStates.keys) {
                guard let key = self.registrations[id]?.chord.keyCode else { continue }
                if let releasedAt = self.pressStates[id]?.poll(keyIsDown: Self.isKeyDown(key), at: time) {
                    self.deliverRelease(id: id, at: releasedAt)
                }
            }
            self.stopPhysicalReleaseTimerIfIdle()
        }
        physicalReleaseTimer = timer
        timer.resume()
    }

    private func stopPhysicalReleaseTimerIfIdle() {
        guard !pressStates.values.contains(where: \.isPressed) else { return }
        physicalReleaseTimer?.cancel()
        physicalReleaseTimer = nil
    }

    // MARK: - Release watching (push-to-talk)

    private var releaseMonitors: [Any] = []
    private var watchedID: UInt32?

    private func deliverRelease(id: UInt32, at time: TimeInterval) {
        if watchedID == id { endReleaseWatch() }
        stopPhysicalReleaseTimerIfIdle()
        if recordedPresses.remove(id) == nil { releaseHandlers[id]?(time) }
    }

    /// Watch the trigger itself while held. Its original key-up timestamp still
    /// applies when the event is delivered after the next physical press.
    private func beginReleaseWatch(id: UInt32, keyCode: UInt32) {
        endReleaseWatch()
        watchedID = id
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard let self, self.watchedID == id, self.registrations[id]?.chord.keyCode == keyCode,
                  UInt32(event.keyCode) == keyCode,
                  self.pressStates[id]?.release(at: event.timestamp) == true else { return }
            self.deliverRelease(id: id, at: event.timestamp)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyUp, handler: handler) {
            releaseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyUp, handler: { event in
            handler(event)
            return event
        }) {
            releaseMonitors.append(local)
        }
    }

    private func endReleaseWatch() {
        watchedID = nil
        for monitor in releaseMonitors {
            NSEvent.removeMonitor(monitor)
        }
        releaseMonitors.removeAll()
    }

    public static func nsFlags(carbonModifiers: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        return flags
    }

    // MARK: - Helpers shared with UI / self-test

    /// Carbon modifier mask → CGEventFlags (for synthesizing the same chord).
    public static func cgFlags(carbonModifiers: UInt32) -> CGEventFlags {
        var flags: CGEventFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
        return flags
    }

    /// Human-readable chord like "⌃⌥D" for HUD/menu strings.
    public static func describe(keyCode: UInt32, modifiers: UInt32) -> String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + keyName(keyCode)
    }

    static func keyName(_ keyCode: UInt32) -> String {
        let fallbackNames: [UInt32: String] = [
            0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J",
            40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T",
            32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        ]
        let specialKeys: [UInt32: String] = [
            49: "Space", 53: "Esc", 36: "Return", 48: "Tab", 51: "Delete",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12",
            UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
            UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
            UInt32(kVK_ForwardDelete): "⌦", UInt32(kVK_Home): "↖", UInt32(kVK_End): "↘",
            UInt32(kVK_PageUp): "⇞", UInt32(kVK_PageDown): "⇟",
            UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15", UInt32(kVK_F16): "F16",
            UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19", UInt32(kVK_F20): "F20",
        ]
        return specialKeys[keyCode] ?? layoutKeyName(keyCode) ?? fallbackNames[keyCode] ?? "key\(keyCode)"
    }

    private static func layoutKeyName(_ keyCode: UInt32) -> String? {
        guard let code = UInt16(exactly: keyCode),
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var output = [UniChar](repeating: 0, count: 8)
        var deadKeyState: UInt32 = 0
        var count = 0
        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                    UInt32(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, output.count, &count, &output)
        guard status == noErr, count > 0 else { return nil }
        let name = String(decoding: output.prefix(count), as: UTF16.self)
        return name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }
            ? name.uppercased() : nil
    }

    private func installEventHandlerIfNeeded() {
        guard !eventHandlerInstalled else { return }
        // Both kinds: pressed drives toggle mode, released drives push-to-talk.
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            let released = GetEventKind(event) == UInt32(kEventHotKeyReleased)
            let time = GetEventTime(event)
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                manager.fire(id: hotKeyID.id, signature: hotKeyID.signature, released: released, at: time)
            }
            return noErr
        }
        InstallEventHandler(
            GetEventDispatcherTarget(),
            callback,
            2,
            &eventTypes,
            Unmanaged.passUnretained(self).toOpaque(),
            nil
        )
        eventHandlerInstalled = true
    }
}
