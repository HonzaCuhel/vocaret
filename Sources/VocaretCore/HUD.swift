import AppKit
import SwiftUI

/// Floating recorder pill near the bottom of the active screen. Non-activating,
/// so keyboard focus stays in the user's app. Renders `CompanionView`; while
/// recording it animates with the live microphone level.
///
/// Two kinds of message: persistent (`show`/`update`, e.g. "● Recording…")
/// and transient (`flash`).
@MainActor
public final class HUD {
    public static let shared = HUD()

    public let model = RecorderModel()

    var isPanelVisible: Bool { panel?.isVisible == true }

    private(set) var isCompactRecorder = false
    var panelSize: NSSize { panel?.frame.size ?? .zero }

    private var panel: NSPanel?
    private var hosting: NSHostingView<AnyView>?
    private var idleDismissal: DispatchWorkItem?
    private var pointerInside = false
    private var persistentText: String?
    private var generation = 0
    private var interactionHidden = false

    private init() {}

    /// A hotkey interaction always has feedback, independent of legacy
    /// companion visibility. No assistant/model settings are constructed here.
    func beginDictation(status: String, hint: String) {
        isCompactRecorder = true
        hosting?.rootView = makeContentView()
        beginPreparing(status: status, hint: hint)
    }

    func makeContentView() -> AnyView {
        if isCompactRecorder {
            return AnyView(RecorderPillView(model: model))
        }
        return AnyView(CompanionView(recorder: model, companion: .shared, app: .shared))
    }

    // MARK: - Recording lifecycle (drives the animation)

    /// Enter the recording phase; `level` is polled every frame.
    public func beginRecording(status: String, hint: String, reopen: Bool = true, level: @escaping () -> Float) {
        if reopen { interactionHidden = false }
        model.beginRecording(status: status, hint: hint)
        model.levelProvider = level
        model.startedAt = Date()
        persistentText = status
        present()
    }

    public func beginTranscribing(status: String, hint: String) {
        model.levelProvider = nil
        model.beginTranscribing(status: status, hint: hint)
        persistentText = status
        present()
    }

    func beginPreparing(status: String, hint: String) {
        interactionHidden = false
        model.endInteraction()
        beginTranscribing(status: status, hint: hint)
    }

    // MARK: - Messages

    /// Show a persistent message (until `hide()` or replaced).
    public func show(_ text: String) {
        persistentText = text
        if model.phase == .hidden {
            model.phase = .message
            model.hintText = ""
        }
        model.statusText = text
        present()
    }

    /// Replace the current persistent message.
    public func update(_ text: String) { show(text) }

    /// Replaceable live recognition text shown below the persistent status.
    public func updatePartial(_ text: String) {
        guard model.phase == .recording || model.phase == .transcribing else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.partialText != trimmed else { return }
        model.partialText = trimmed
        layout()
    }

    public func clearPartial() {
        model.partialText = ""
        layout()
    }

    /// Show a transient message and then hide. A flash always ENDS the current
    /// interaction, so it clears the persistent message rather than restoring it.
    public func flash(_ text: String, seconds: TimeInterval = 2.5) {
        let completedCapture = model.phase == .recording || model.phase == .transcribing
        persistentText = nil
        model.endInteraction()
        model.levelProvider = nil
        model.phase = .message
        model.statusText = text
        present()
        let shownGeneration = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == shownGeneration else { return }
            self.hide(immediately: completedCapture)
        }
    }

    /// Completed dictation bypasses the companion idle timeout and hover state.
    public func hide(immediately: Bool = false) {
        persistentText = nil
        generation += 1
        model.levelProvider = nil
        model.startedAt = nil
        model.endInteraction()
        model.phase = .hidden
        guard !immediately, !isCompactRecorder, SettingsStore.shared.showHUD else {
            dismissCompanion()
            isCompactRecorder = false
            return
        }
        scheduleIdleDismissal()
    }

    func showCompanion() {
        guard !isCompactRecorder || model.phase == .hidden else { return }
        isCompactRecorder = false
        hosting?.rootView = makeContentView()
        SettingsStore.shared.showHUD = true
        interactionHidden = false
        present()
    }

    /// Hide this interaction without disabling feedback for the next recording.
    func hideCompanion() {
        interactionHidden = true
        dismissCompanion()
    }

    func dismissCompanion() {
        idleDismissal?.cancel()
        pointerInside = false
        panel?.orderOut(nil)
        hosting?.rootView = AnyView(EmptyView())
    }

    func resizeCompanion() {
        scheduleIdleDismissal()
        layout()
        DispatchQueue.main.async { [weak self] in self?.layout() }
    }

    func setPointerInside(_ inside: Bool) {
        pointerInside = inside
        scheduleIdleDismissal()
    }

    private func scheduleIdleDismissal() {
        idleDismissal?.cancel()
        let companion = CompanionModel.shared
        guard model.phase == .hidden, companion.canAutoHide, !pointerInside else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model.phase == .hidden, CompanionModel.shared.canAutoHide, !self.pointerInside else { return }
            self.panel?.orderOut(nil)
        }
        idleDismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func present() {
        guard (isCompactRecorder || SettingsStore.shared.showHUD), !interactionHidden else { return }
        if panel == nil { build() }
        else if panel?.isVisible != true { hosting?.rootView = makeContentView() }
        (panel as? CompanionPanel)?.allowsKeyFocus = !isCompactRecorder
        if isCompactRecorder, panel?.isKeyWindow == true {
            // Changing eligibility does not revoke focus already held by an
            // editing companion. Order it out before presenting the recorder.
            panel?.orderOut(nil)
        }
        generation += 1
        layout()
        panel?.orderFrontRegardless()
        scheduleIdleDismissal()
    }

    private func build() {
        let panel = CompanionPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 60),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.allowsKeyFocus = !isCompactRecorder
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // the SwiftUI pill draws its own
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = true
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
        guard let panel else { return }
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screenFrame = screen?.visibleFrame else { return }
        if isCompactRecorder {
            let transcriptHeight = RecorderTranscriptPresentation.presentation(model.partialText, width: 388,
                font: .systemFont(ofSize: 15, weight: .medium), lineLimit: 3).height
            let size = NSSize(width: min(420, screenFrame.width), height: max(86, min(176, transcriptHeight + 86)))
            let origin = NSPoint(x: screenFrame.midX - size.width / 2, y: screenFrame.minY + 54)
            panel.setFrame(NSRect(origin: origin, size: size), display: true)
            return
        }
        let companion = CompanionModel.shared
        let expanded = companion.expanded || companion.mode != .dictation || companion.editingMemory
        let fittingHeight = hosting?.fittingSize.height ?? 0
        let height = fittingHeight > 80 ? fittingHeight : (expanded ? 640 : 220)
        let size = NSSize(width: 460, height: min(screenFrame.height, height))
        let previous = panel.frame
        let x = panel.isVisible ? previous.minX : screenFrame.midX - size.width / 2
        let y = panel.isVisible ? previous.minY : screenFrame.minY + 60
        let origin = NSPoint(x: min(max(x, screenFrame.minX), screenFrame.maxX - size.width),
                             y: min(max(y, screenFrame.minY), screenFrame.maxY - size.height))
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

private final class CompanionPanel: NSPanel {
    var allowsKeyFocus = true
    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }
}
