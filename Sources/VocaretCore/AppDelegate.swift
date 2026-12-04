import AppKit

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusItemController?
    private let dictation = DictationController()
    private let meeting = MeetingController()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Appearance.apply(SettingsStore.shared.appearance)
        MainWindowController.installMainMenu()
        statusController = StatusItemController(dictation: dictation, meeting: meeting)
        AppModel.shared.toggleMeeting = { [weak self] in self?.meeting.toggle() }
        HUD.shared.model.cancelRecording = { [weak self] in
            self?.dictation.cancel()
            self?.meeting.cancel()
        }
        HUD.shared.model.stopRecording = { [weak self] in
            guard let self else { return }
            if self.dictation.state == .recording { self.dictation.toggle() }
            if self.meeting.state == .recording { self.meeting.toggle() }
        }
        registerHotkeys()
        LLMCleaner.shared.reapStaleServer()
        MediaPauser.shared.primePermissions()
        registerDebugIPC()

        // First launch: open the window so a new user sees what this is and
        // where the shortcut lives, instead of an unexplained menu-bar glyph.
        if !SettingsStore.shared.hasShownWindow {
            SettingsStore.shared.hasShownWindow = true
            MainWindowController.shared.show()
        }

        // A cached stream can warm up in the background after an explicit
        // offline dictation selection. The usual idle timer still unloads it.
        let settings = SettingsStore.shared
        if settings.offlineDictation, settings.asrEngine == "soniox", settings.keepModelLoaded,
           NemotronEngine.hasCachedStreamingModel(in: settings.modelsDir) {
            Task { await Transcriber.shared.preloadForDictation() }
        }

        Task { @MainActor in
            let settings = SettingsStore.shared
            let target = ModelLifecyclePolicy.preloadTarget(engine: settings.dictationEngine)
            let preloads = ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: settings.dictationEngine,
                keepLoaded: settings.keepModelLoaded)
            if preloads {
                await Transcriber.shared.preloadForDictation()
            }
            let ready: Bool
            if target == .none {
                ready = await Transcriber.shared.isReady
            } else if !preloads {
                ready = true
            } else {
                ready = await Transcriber.shared.isReady
            }
            // Don't talk over an active recording the user already started.
            guard !CaptureState.isActive else { return }
            if !ready {
                let status = target == .none ? "Add your Soniox API key in Settings to use live transcription"
                    : "Speech model failed to load — check the log"
                HUD.shared.flash(status, seconds: 5)
            }
            // Only now (never before the model is up — a modal alert would
            // stall the launch path) nag about the permission that makes
            // dictation actually appear where the cursor is.
            warnIfAccessibilityMissing()
        }
    }

    /// Debug-only (defaults write com.jancuhel.vocaret debugIPC -bool YES):
    /// lets a local test drive dictation exactly like the hotkey would.
    /// Off by default — anyone local can post distributed notifications.
    private func registerDebugIPC() {
        guard UserDefaults.standard.bool(forKey: "debugIPC") else { return }
        Log.warn("debugIPC enabled — dictation can be toggled by local processes")
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.jancuhel.vocaret.debug.toggleDictation"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.dictation.toggle() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.jancuhel.vocaret.debug.mediaPlay"), object: nil, queue: nil
        ) { _ in
            for player in MediaPauser.shared.runningPlayers() { MediaPauser.shared.send("play", to: player) }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowController.shared.show()
        return true
    }

    @objc public func openMainWindowFromMenu(_ sender: Any?) {
        MainWindowController.shared.show()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        // Finalize any WAV being written and free the LLM server.
        meeting.stopForTermination()
        dictation.stopForTermination()
        LLMCleaner.shared.terminateServerNow()
    }

    /// Without Accessibility the app can only put text on the clipboard, which
    /// looks exactly like "dictation is broken". Say so up front, once.
    private func warnIfAccessibilityMissing() {
        guard !Permissions.accessibilityGranted(promptIfNeeded: false) else { return }
        Log.warn("Accessibility not granted — auto-paste unavailable")
        let alert = NSAlert()
        alert.messageText = "Vocaret needs Accessibility permission"
        alert.informativeText = """
        Without it, dictated text can only be copied to the clipboard instead of being typed \
        where your cursor is.

        Enable Vocaret in System Settings → Privacy & Security → Accessibility.

        (If it is already listed, switch it off and on again — a rebuilt app counts as a new app.)
        """
        alert.addButton(withTitle: "Open Accessibility Settings")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            Permissions.openAccessibilitySettings()
        }
    }

    private func registerHotkeys() {
        for target in ShortcutTarget.allCases {
            let shortcut = SettingsStore.shared.shortcut(for: target)
            do {
                try registerHotkey(shortcut, for: target)
            } catch {
                HUD.shared.flash("\(shortcut.label) · \(L("Shortcut unavailable. Set a new one in Settings."))", seconds: 5)
                Log.error("Hotkey registration failed: \(error)")
            }
        }
    }

    func changeShortcut(_ shortcut: ShortcutChord, for target: ShortcutTarget) throws {
        guard !CaptureState.isActive else { throw ShortcutChangeError.captureActive }
        let settings = SettingsStore.shared
        guard shortcut != settings.shortcut(for: target.other) else { throw ShortcutChangeError.alreadyUsed }
        guard !shortcut.isStandardCommand, !shortcut.isSystemShortcut else { throw ShortcutChangeError.systemCommand }
        do {
            try registerHotkey(shortcut, for: target)
        } catch {
            throw ShortcutChangeError.registrationFailed
        }
        settings.setShortcut(shortcut, for: target)
    }

    private func registerHotkey(_ shortcut: ShortcutChord, for target: ShortcutTarget) throws {
        let manager = HotkeyManager.shared
        switch target {
        case .dictation:
            try manager.registerTimed(id: target.id, keyCode: shortcut.keyCode, modifiers: shortcut.modifiers,
                handler: { [weak self] in self?.dictation.toggle(at: $0) },
                onRelease: { [weak self] in self?.dictation.hotkeyReleased(at: $0) })
        case .meeting:
            try manager.register(id: target.id, keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
                self?.meeting.toggle()
            }
        }
    }
}
