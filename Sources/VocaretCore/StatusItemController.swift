import AppKit

/// Menu-bar recording commands, status and quick access to settings.
@MainActor
public final class StatusItemController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let dictation: DictationController
    private let meeting: MeetingController

    private let dictationItem = NSMenuItem()
    private let meetingItem = NSMenuItem()
    private let cancelItem = NSMenuItem()
    private let stateItem = NSMenuItem()
    private let accessibilityWarningItem = NSMenuItem()
    private let copyLastItem = NSMenuItem()

    public init(dictation: DictationController, meeting: MeetingController) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.dictation = dictation
        self.meeting = meeting
        super.init()

        dictation.onStateChange = { [weak self] _ in self?.refresh() }
        meeting.onStateChange = { [weak self] _ in self?.refresh() }

        statusItem.menu = buildMenu()
        refresh()
        NotificationCenter.default.addObserver(forName: .vocaretUILanguageChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.statusItem.menu = self.buildMenu()
                self.refresh()
            }
        }
    }

    // MARK: - Menu construction

    private func buildMenu() -> NSMenu {
        // The long-lived items below are reused across rebuilds (interface
        // language change). AppKit throws if an item is added while it still
        // belongs to the previous menu — and an exception thrown from a
        // MainActor task wedges the main dispatch queue for good.
        for item in [stateItem, accessibilityWarningItem, dictationItem, meetingItem, cancelItem, copyLastItem] {
            item.menu?.removeItem(item)
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        stateItem.isEnabled = false
        menu.addItem(stateItem)

        // Shown only while Accessibility is missing — the one condition that
        // makes dictation look silently broken.
        accessibilityWarningItem.title = L("⚠︎ Accessibility not granted — click to fix")
        accessibilityWarningItem.target = self
        accessibilityWarningItem.action = #selector(fixAccessibility)
        menu.addItem(accessibilityWarningItem)

        // Menu items show the configured global hotkeys as a hint only (the
        // Carbon hotkeys do the actual work system-wide).
        dictationItem.target = self
        dictationItem.action = #selector(toggleDictation)
        menu.addItem(dictationItem)

        meetingItem.target = self
        meetingItem.action = #selector(toggleMeeting)
        menu.addItem(meetingItem)

        cancelItem.title = L("Cancel")
        cancelItem.target = self
        cancelItem.action = #selector(cancelRecording)
        menu.addItem(cancelItem)

        menu.addItem(.separator())

        copyLastItem.target = self
        copyLastItem.action = #selector(copyLastTranscript)
        menu.addItem(copyLastItem)

        let openWindow = NSMenuItem(title: L("Open Vocaret…"), action: #selector(openMainWindow), keyEquivalent: "o")
        openWindow.target = self
        menu.addItem(openWindow)
        let settings = NSMenuItem(title: L("Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let more = NSMenu()
        more.autoenablesItems = false
        let languageMenu = NSMenu()
        for (title, code) in [("Auto-detect", "auto"), ("Čeština", "cs"), ("English", "en")] {
            let item = NSMenuItem(title: L(title), action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = code
            languageMenu.addItem(item)
        }
        let languageItem = NSMenuItem(title: L("Dictation language"), action: nil, keyEquivalent: "")
        languageItem.submenu = languageMenu
        more.addItem(languageItem)

        let appearanceMenu = NSMenu()
        for option in Appearance.options {
            let item = NSMenuItem(title: L(option.title), action: #selector(selectAppearance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "appearance:" + option.id
            appearanceMenu.addItem(item)
        }
        let appearanceItem = NSMenuItem(title: L("Appearance"), action: nil, keyEquivalent: "")
        appearanceItem.submenu = appearanceMenu
        more.addItem(appearanceItem)

        more.addItem(makeToggle(title: L("Hold Hotkey to Talk (release inserts)"), action: #selector(togglePushToTalk)))
        more.addItem(makeToggle(title: L("Pause Music While Recording"), action: #selector(togglePauseMedia)))
        more.addItem(makeToggle(title: L("Structure Meetings with AI"), action: #selector(toggleCleanMeetings)))
        more.addItem(makeToggle(title: L("Keep Meeting Audio Files"), action: #selector(toggleKeepRecordings)))
        more.addItem(makeToggle(title: L("Start at Login"), action: #selector(toggleLoginItem)))

        more.addItem(.separator())

        let addWord = NSMenuItem(title: L("Add Word to Vocabulary…"), action: #selector(addVocabularyWord), keyEquivalent: "")
        addWord.target = self
        more.addItem(addWord)

        let openVocabulary = NSMenuItem(title: L("Edit Vocabulary…"), action: #selector(openVocabularyFile), keyEquivalent: "")
        openVocabulary.target = self
        more.addItem(openVocabulary)

        more.addItem(.separator())

        let openHistory = NSMenuItem(title: L("Open Dictation History"), action: #selector(openDictationHistory), keyEquivalent: "")
        openHistory.target = self
        more.addItem(openHistory)

        let openFolder = NSMenuItem(title: L("Open Meetings Folder"), action: #selector(openMeetingsFolder), keyEquivalent: "")
        openFolder.target = self
        more.addItem(openFolder)

        let permissions = NSMenuItem(title: L("Check Permissions…"), action: #selector(checkPermissions), keyEquivalent: "")
        permissions.target = self
        more.addItem(permissions)

        let moreItem = NSMenuItem(title: L("More"), action: nil, keyEquivalent: "")
        moreItem.submenu = more
        menu.addItem(moreItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("Quit Vocaret"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    private func makeToggle(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: - State display

    public func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
    }

    private func refresh() {
        let settings = SettingsStore.shared
        let accessibilityOK = Permissions.accessibilityGranted(promptIfNeeded: false)
        accessibilityWarningItem.isHidden = accessibilityOK

        copyLastItem.title = L("Copy Last Dictation")
        copyLastItem.isEnabled = TranscriptHistory.shared.last != nil

        let symbolName: String
        let stateText: String
        switch (dictation.state, meeting.state) {
        case (.recording, _):
            symbolName = "mic.fill"
            stateText = L("Recording dictation…")
        case (.transcribing, _):
            symbolName = "waveform"
            stateText = L("Transcribing dictation…")
        case (_, .recording):
            symbolName = "record.circle"
            stateText = L("Recording meeting…")
        case (_, .processing):
            symbolName = "waveform"
            stateText = L("Processing meeting…")
        default:
            symbolName = accessibilityOK ? "mic" : "mic.badge.xmark"
            stateText = ""
        }
        statusItem.button?.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: "Vocaret"
        )
        stateItem.title = stateText
        stateItem.isHidden = stateText.isEmpty
        dictationItem.isEnabled = !CaptureState.isActive || dictation.state == .recording
        meetingItem.isEnabled = !CaptureState.isActive || meeting.state == .recording

        dictationItem.title = (dictation.state == .recording ? L("Stop Dictation & Insert") : L("Start Dictation"))
            + "  \(settings.dictationHotkeyLabel)"
        meetingItem.title = (meeting.state == .recording ? L("Stop Meeting & Transcribe") : L("Start Meeting Transcription"))
            + "  \(settings.meetingHotkeyLabel)"
        cancelItem.isHidden = !CaptureState.isActive

        if let menu = statusItem.menu { updateChecks(in: menu, settings: settings) }
    }

    private func updateChecks(in menu: NSMenu, settings: SettingsStore) {
        for item in menu.items {
            if let code = item.representedObject as? String {
                let selected = code.hasPrefix("appearance:")
                    ? settings.appearance == String(code.dropFirst("appearance:".count))
                    : settings.dictationLanguage == code
                item.state = selected ? .on : .off
            }
            switch item.action {
            case #selector(togglePushToTalk): item.state = settings.pushToTalk ? .on : .off
            case #selector(togglePauseMedia): item.state = settings.pauseMediaWhileRecording ? .on : .off
            case #selector(toggleCleanMeetings): item.state = settings.cleanMeetings ? .on : .off
            case #selector(toggleKeepRecordings): item.state = settings.keepRecordings ? .on : .off
            case #selector(toggleLoginItem):
                item.state = LoginItem.isEnabled ? .on : .off
                item.isEnabled = LoginItem.isBundled
            default: break
            }
            if let submenu = item.submenu { updateChecks(in: submenu, settings: settings) }
        }
    }

    // MARK: - Actions

    @objc private func toggleDictation() { dictation.toggle() }
    @objc private func toggleMeeting() { meeting.toggle() }

    @objc private func cancelRecording() {
        dictation.cancel()
        meeting.cancel()
    }

    @objc private func selectAppearance(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, raw.hasPrefix("appearance:") {
            Appearance.set(String(raw.dropFirst("appearance:".count)))
            refresh()
        }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String, !code.hasPrefix("appearance:") {
            let settings = SettingsStore.shared
            settings.dictationLanguage = code
            if settings.dictationEngine == "nemotron", !CaptureState.isActive {
                Task { await Transcriber.shared.preloadForDictation() }
            }
            refresh()
        }
    }

    @objc private func togglePushToTalk() {
        SettingsStore.shared.pushToTalk.toggle()
        refresh()
    }

    @objc private func togglePauseMedia() {
        SettingsStore.shared.pauseMediaWhileRecording.toggle()
        refresh()
    }

    @objc private func toggleCleanMeetings() {
        SettingsStore.shared.cleanMeetings.toggle()
        refresh()
    }

    @objc private func toggleKeepRecordings() {
        SettingsStore.shared.keepRecordings.toggle()
        refresh()
    }

    @objc private func toggleLoginItem() {
        LoginItem.setEnabled(!LoginItem.isEnabled)
        refresh()
    }

    @objc private func addVocabularyWord() {
        let alert = NSAlert()
        alert.messageText = "Add a word to your vocabulary"
        alert.informativeText = """
        Vocaret will always spell it this way — product names, jargon, names of \
        people. Type it exactly as you want it written.
        """
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "e.g. Core ML"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let word = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        Vocabulary.shared.addTerm(word)
        HUD.shared.flash("“\(word)” added to your vocabulary", seconds: 3)
    }

    @objc private func openVocabularyFile() {
        guard let url = Vocabulary.shared.vocabularyFileURL else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            Vocabulary.shared.save()
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyLastTranscript() {
        guard DictationFinalizer.copyLast(from: .shared, write: { text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }) else { return }
        HUD.shared.flash("Last dictation copied — press ⌘V", seconds: 3)
    }

    @objc private func openDictationHistory() {
        let url = TranscriptHistory.shared.fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            HUD.shared.flash("No dictation history yet", seconds: 3)
        }
    }

    @objc private func openMainWindow() {
        MainWindowController.shared.show()
    }

    @objc private func openSettings() {
        MainWindowController.shared.show(section: .settings)
    }

    @objc private func fixAccessibility() {
        _ = Permissions.accessibilityGranted(promptIfNeeded: true)
        Permissions.openAccessibilitySettings()
    }

    @objc private func openMeetingsFolder() {
        NSWorkspace.shared.open(SettingsStore.shared.meetingsDir)
    }

    @objc private func checkPermissions() {
        let microphone: String
        switch Permissions.microphoneStatus {
        case .authorized: microphone = "granted"
        case .notDetermined: microphone = "not requested yet (starts with first recording)"
        default: microphone = "DENIED — enable in System Settings → Privacy → Microphone"
        }
        let accessibility = Permissions.accessibilityGranted(promptIfNeeded: false)
            ? "granted"
            : "NOT granted — needed to auto-paste; System Settings → Privacy → Accessibility"

        let alert = NSAlert()
        alert.messageText = "Vocaret Permissions"
        alert.informativeText = """
        Microphone: \(microphone)
        Accessibility (auto-paste): \(accessibility)
        System Audio Recording: macOS asks the first time you start a meeting transcription.
        """
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open Accessibility Settings")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            Permissions.openAccessibilitySettings()
        }
    }
}
