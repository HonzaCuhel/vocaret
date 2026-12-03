import AppKit
import Carbon.HIToolbox
import SwiftUI

struct ShortcutSettingsRow: View {
    let target: ShortcutTarget
    @State private var chord: ShortcutChord
    @State private var isRecording = false
    @State private var problem: String?

    init(target: ShortcutTarget) {
        self.target = target
        _chord = State(initialValue: SettingsStore.shared.shortcut(for: target))
    }

    private var title: String { target == .dictation ? L("Dictation shortcut") : L("Meeting shortcut") }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(title) {
                HStack(spacing: 8) {
                    Text(chord.label)
                        .font(.system(.body, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityLabel(Text(chord.label))
                    Button(isRecording ? L("Cancel") : L("Change…")) {
                        problem = nil
                        if !isRecording, CaptureState.isActive {
                            problem = ShortcutChangeError.captureActive.localizedDescription
                        } else {
                            isRecording.toggle()
                        }
                    }
                    .accessibilityHint(Text(title))
                    if chord != target.defaultChord, !isRecording {
                        Button(L("Reset to default")) { apply(target.defaultChord) }
                            .accessibilityHint(Text(title))
                    }
                }
            }
            if isRecording {
                Text(L("Press a key with Control, Option, or Command. Escape cancels."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .background(ShortcutKeyCapture(isRecording: isRecording, record: apply, cancel: { isRecording = false }))
    }

    private func apply(_ newChord: ShortcutChord) {
        isRecording = false
        do {
            guard let delegate = NSApp.delegate as? AppDelegate else { throw ShortcutChangeError.registrationFailed }
            try delegate.changeShortcut(newChord, for: target)
            chord = newChord
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// The keyboard monitor is active only while the user edits a shortcut in the
/// key window. The app's own Carbon hotkeys also reach this recorder so trying
/// either existing chord never starts an unexpected recording.
private struct ShortcutKeyCapture: NSViewRepresentable {
    var isRecording: Bool
    var record: (ShortcutChord) -> Void
    var cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        if isRecording, let window = view.window, window.isKeyWindow {
            context.coordinator.start(window: window, capture: self)
        } else {
            context.coordinator.stop()
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

    final class Coordinator {
        private let owner = UUID()
        private var monitor: Any?
        private var windowObserver: NSObjectProtocol?
        private var capture: ShortcutKeyCapture?
        private var pendingChord: ShortcutChord?

        func start(window: NSWindow, capture: ShortcutKeyCapture) {
            self.capture = capture
            guard monitor == nil else { return }
            let oldRecorder = HotkeyManager.shared.shortcutRecorder
            HotkeyManager.shared.shortcutRecorder = (owner, { [weak self, weak window] chord in
                guard let self, window?.isKeyWindow == true else { return false }
                self.finish(with: chord)
                return true
            }, { [weak self] in self?.finish() })
            // Defer any other row's state update until after SwiftUI's update pass.
            if let oldRecorder { DispatchQueue.main.async(execute: oldRecorder.cancel) }

            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self, weak window] event in
                guard let self, let window, event.window === window else { return event }
                if event.type == .keyUp {
                    guard let pending = self.pendingChord, pending.keyCode == UInt32(event.keyCode) else { return event }
                    self.finish(with: pending)
                    return nil
                }
                let chord = ShortcutChord(event: event)
                switch Int(event.keyCode) {
                case kVK_Escape:
                    self.finish()
                    return nil
                case kVK_Tab where !chord.canRecord:
                    self.finish()
                    return event
                default:
                    // Register only after key-up so a held key cannot start
                    // capturing audio through its newly registered shortcut.
                    if chord.canRecord, !event.isARepeat, self.pendingChord == nil { self.pendingChord = chord }
                    return nil
                }
            }
            windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                                    object: window, queue: .main) { [weak self] _ in
                self?.finish()
            }
        }

        private func finish(with chord: ShortcutChord? = nil) {
            let lastCapture = capture
            stop()
            if let chord { lastCapture?.record(chord) } else { lastCapture?.cancel() }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
            if HotkeyManager.shared.shortcutRecorder?.owner == owner { HotkeyManager.shared.shortcutRecorder = nil }
            monitor = nil
            windowObserver = nil
            capture = nil
            pendingChord = nil
        }
    }
}
