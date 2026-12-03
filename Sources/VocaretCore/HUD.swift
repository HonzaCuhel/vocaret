import AppKit
import SwiftUI

/// Floating recorder near the bottom of the active screen. It never takes
/// keyboard focus from the app receiving the transcription.
@MainActor
public final class HUD {
    public static let shared = HUD()

    public let model = RecorderModel()

    var isPanelVisible: Bool { panel?.isVisible == true }
    var panelSize: NSSize { panel?.frame.size ?? .zero }

    private var panel: NSPanel?
    private var hosting: NSHostingView<AnyView>?
    private var generation = 0
    private var isDictation = false

    private init() {}

    /// Hotkey dictation always shows feedback.
    func beginDictation(status: String, hint: String) {
        isDictation = true
        beginPreparing(status: status, hint: hint)
    }

    func makeContentView() -> AnyView {
        AnyView(RecorderPillView(model: model))
    }

    public func beginRecording(status: String, hint: String, level: @escaping () -> Float) {
        model.beginRecording(status: status, hint: hint)
        model.levelProvider = level
        model.startedAt = Date()
        present()
    }

    public func beginTranscribing(status: String, hint: String) {
        model.levelProvider = nil
        model.beginTranscribing(status: status, hint: hint)
        present()
    }

    func beginPreparing(status: String, hint: String) {
        model.endInteraction()
        beginTranscribing(status: status, hint: hint)
    }

    public func update(_ text: String) {
        if model.phase == .hidden { model.phase = .message }
        model.statusText = text
        present()
    }

    public func updatePartial(_ text: String) {
        guard model.phase == .recording || model.phase == .transcribing else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.partialText != trimmed else { return }
        model.partialText = trimmed
        layout()
    }

    public func flash(_ text: String, seconds: TimeInterval = 2.5) {
        model.endInteraction()
        model.levelProvider = nil
        model.startedAt = nil
        model.phase = .message
        model.statusText = text
        present()
        let shownGeneration = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == shownGeneration else { return }
            self.hide()
        }
    }

    func setMeetingPanelVisible(_ visible: Bool) {
        guard !isDictation, model.phase == .recording || model.phase == .transcribing else { return }
        if visible {
            present()
        } else {
            panel?.orderOut(nil)
            hosting?.rootView = AnyView(EmptyView())
        }
    }

    public func hide() {
        generation += 1
        isDictation = false
        model.levelProvider = nil
        model.startedAt = nil
        model.endInteraction()
        model.phase = .hidden
        panel?.orderOut(nil)
        hosting?.rootView = AnyView(EmptyView())
    }

    private func present() {
        generation += 1
        guard isDictation || SettingsStore.shared.showHUD else { return }
        if panel == nil { build() }
        else if panel?.isVisible != true { hosting?.rootView = makeContentView() }
        layout()
        panel?.orderFrontRegardless()
    }

    private func build() {
        let panel = RecorderPanel(
            contentRect: NSRect(x: 0, y: 0, width: RecorderTranscriptPresentation.panelWidth, height: 86),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false

        let hosting = NSHostingView(rootView: makeContentView())
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            hosting.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        panel.contentView = container
        self.panel = panel
        self.hosting = hosting
    }

    private func layout() {
        guard let panel,
              let screenFrame = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let width = min(RecorderTranscriptPresentation.panelWidth, screenFrame.width)
        let height = model.caption.text.isEmpty ? 86 : min(176, model.caption.height + 96)
        let size = NSSize(width: width, height: height)
        let origin = NSPoint(x: screenFrame.midX - size.width / 2, y: screenFrame.minY + 54)
        let frame = NSRect(origin: origin, size: size)
        if panel.frame != frame { panel.setFrame(frame, display: false) }
    }
}

private final class RecorderPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
