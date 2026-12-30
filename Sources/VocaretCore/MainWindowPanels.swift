import AppKit
import SwiftUI

/// Renders our own Markdown (headings, bold, bullets) well enough to read
/// meeting notes; falls back to plain text for anything exotic.
struct MarkdownText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                if line.hasPrefix("# ") {
                    Text(line.dropFirst(2)).font(.title2.weight(.semibold)).padding(.top, 4)
                } else if line.hasPrefix("## ") {
                    Text(line.dropFirst(3)).font(.headline).padding(.top, 8)
                } else if line.hasPrefix("> ") {
                    Text(inline(String(line.dropFirst(2)))).foregroundStyle(.secondary).italic()
                } else if line.hasPrefix("- ") {
                    HStack(alignment: .top, spacing: 6) { Text("•"); Text(inline(String(line.dropFirst(2)))) }
                } else if line == "---" {
                    Divider()
                } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(inline(line))
                }
            }
        }
        .textSelection(.enabled)
        .font(.system(size: 14))
    }

    private func inline(_ line: String) -> AttributedString {
        (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
    }
}

// MARK: - Coach

struct CoachView: View {
    @EnvironmentObject var model: AppModel
    @State private var showAnalysis = false
    @State private var showReading = false

    var body: some View {
        let language = L10n.languageCode
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("Speaking coach")).font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text(L("Two weeks of dictation, analyzed on this Mac."))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.runCoach()
                    } label: {
                        if model.coachRunning {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(L("Analyzing…"))
                            }
                        } else {
                            Text(L(model.coachReport == nil ? "Analyze my speaking" : "Analyze again"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.coachRunning || model.records.isEmpty)
                }

                if let report = model.coachReport, report.languageCode == language {
                    let tip = report.advice ?? report.fallbackTip
                    if let tip {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(L("Your next tip"), systemImage: "lightbulb")
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                            Text(tip).font(.title3).lineSpacing(3).textSelection(.enabled)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                    }
                    Divider()
                    DisclosureGroup(L("Analysis details"), isExpanded: $showAnalysis) {
                        analysis(report)
                    }
                    DisclosureGroup(L("Worth reading"), isExpanded: $showReading) {
                        reading(report)
                    }
                } else if model.coachReport != nil {
                    ProgressView(L("Updating tip…")).controlSize(.small)
                } else if model.records.isEmpty {
                    ContentUnavailableView(L("Nothing to coach yet"), systemImage: "graduationcap",
                        description: Text(L("Dictate for a day or two, then come back.")))
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
            }
            .padding(24)
        }
        .navigationTitle(L("Coach"))
        .task(id: language) { await model.refreshCoachLanguage() }
    }

    private func analysis(_ report: CoachReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            metrics(report)
            ForEach(Array(report.observations.enumerated()), id: \.offset) { _, observation in
                Label(observation, systemImage: "circle.fill").font(.callout)
            }
            if report.advice == nil {
                Text(L(model.llmAvailable
                       ? "The local model did not return a personalized tip."
                       : "For personalized tips, install the optional local model with scripts/setup_llm.sh."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            let date = report.generatedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)
                .locale(Locale(identifier: L10n.languageCode)))
            Text("\(L("Dictations")) \(report.sampleSize) · \(L("Words")) \(report.wordsAnalyzed) · \(date)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 12)
    }

    private func reading(_ report: CoachReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(report.books) { book in
                VStack(alignment: .leading, spacing: 4) {
                    if let url = URL(string: book.url) {
                        Link(destination: url) { Text(book.title).fontWeight(.semibold) }
                    } else {
                        Text(book.title).fontWeight(.semibold)
                    }
                    Text(book.author).foregroundStyle(.secondary)
                    Text(book.why)
                    if let because = book.pickedBecause {
                        Text(because).font(.caption).foregroundStyle(.secondary)
                    }
                    if let czechEdition = book.czechEdition {
                        if let url = book.czechURL.flatMap(URL.init(string:)) {
                            Link(L("Czech edition") + " · " + czechEdition, destination: url).font(.caption)
                        } else {
                            Text(L("Czech edition") + " · " + czechEdition).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metrics(_ report: CoachReport) -> some View {
        let locale = Locale(identifier: L10n.languageCode)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12)], spacing: 12) {
            StatCard(title: L("Filler words"), value: String(format: "%.1f%%", locale: locale, report.fillerRate),
                     detail: report.topFillers.isEmpty ? L("of all words") : report.topFillers.prefix(3).joined(separator: ", "),
                     symbol: "ellipsis.bubble")
            StatCard(title: L("Sentence length"), value: String(format: "%.0f", locale: locale, report.averageSentenceLength),
                     detail: L("words on average"), symbol: "text.alignleft")
            StatCard(title: L("Vocabulary"), value: String(format: "%.0f%%", locale: locale, report.vocabularyRichness * 100),
                     detail: L("distinct words per 100"), symbol: "character.book.closed")
            StatCard(title: L("Pace"), value: report.averageWPM > 0 ? "\(Int(report.averageWPM))" : "—",
                     detail: L("words per minute"), symbol: "gauge.with.dots.needle.50percent")
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var settings = SettingsSnapshot()
    @State private var vocabularyText = ""
    @State private var sonioxKeyEntry = ""
    @State private var sonioxKeySaved = false
    @State private var sonioxKeyStatus: String?
    @State private var sonioxKeyBusy = false
    @State private var sonioxUsage: SonioxUsageSnapshot?
    @State private var sonioxUsageStatus: String?
    @State private var sonioxUsageBusy = false
    @State private var openAIKeyEntry = ""
    @State private var openAIKeySaved = false
    @State private var openAIKeyStatus: String?
    @State private var openAIKeyBusy = false

    @AppStorage("lastSettingsPane") private var pane = Pane.dictation
    @State private var showSonioxUsage = false

    private enum Pane: String, CaseIterable {
        case dictation, meetings, general, vocabulary, privacy

        var title: String {
            switch self {
            case .dictation: L("Dictation")
            case .meetings: L("Meetings")
            case .general: L("General")
            case .vocabulary: L("Vocabulary")
            case .privacy: L("Privacy")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(L("Settings"), selection: $pane) {
                ForEach(Pane.allCases, id: \.self) { pane in
                    Text(pane.title).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(L("Settings categories"))
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            Form {
                switch pane {
                case .dictation: dictationPane
                case .meetings: meetingsPane
                case .general: generalPane
                case .vocabulary: vocabularyPane
                case .privacy: privacyPane
                }
            }
            .formStyle(.grouped)
            .id(pane)
        }
        .navigationTitle(L("Settings"))
        .onAppear {
            settings = SettingsSnapshot()
            vocabularyText = Vocabulary.shared.terms.joined(separator: "\n")
            refreshSonioxKeyStatus()
            refreshOpenAIKeyStatus()
            model.refreshStatus()
        }
        .onChange(of: settings) { old, new in new.apply(changedFrom: old) }
        .task(id: "\(pane.rawValue)-\(settings.asrEngine)-\(showSonioxUsage)-\(sonioxKeySaved)-\(settings.sonioxRegion)") {
            if pane == .dictation, settings.asrEngine == "soniox", showSonioxUsage, sonioxKeySaved {
                await refreshSonioxUsage()
            } else if !sonioxKeySaved {
                sonioxUsage = nil
                sonioxUsageStatus = nil
            }
        }
    }

    @ViewBuilder private var dictationPane: some View {
        Section(L("Shortcuts")) {
            ShortcutSettingsRow(target: .dictation)
            Toggle(L("Hold to talk"), isOn: $settings.pushToTalk)
                .help(L("Hold to talk (release inserts); a quick tap toggles"))
            Toggle(L("Type while speaking"), isOn: $settings.liveInsertion)
            Text(L("Supported editors see draft words as you speak. Moving the cursor stops live typing. Other editors receive the finished text."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Section(L("Transcription")) {
            Picker(L("Speech engine"), selection: $settings.speechSelection) {
                Text("Nemotron Unified").tag(SpeechSelection.nemotron)
                Text("Parakeet").tag(SpeechSelection.parakeet)
                Text(L("Soniox Live")).tag(SpeechSelection.soniox)
                Text(L("Nemotron · Soniox for meetings")).tag(SpeechSelection.localWithSonioxMeetings)
            }
            Text(speechEngineDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            languagePicker("Spoken language", selection: $settings.dictationLanguage)
            if settings.dictationLanguage == "auto" {
                if settings.dictationEngine == "nemotron" {
                    Text(L("For Czech dictation, choose Czech for better accuracy. Use Auto-detect to switch languages while speaking."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                detectionLanguagePicker(selection: $settings.savedDictationAutoLanguages,
                    suggested: sonioxSystemLanguages, engine: settings.dictationEngine)
            }

            if settings.asrEngine == "soniox" {
                Picker(L("Processing region"), selection: $settings.sonioxRegion) {
                    Text(L("European Union")).tag("eu")
                    Text(L("United States")).tag("us")
                }
                if sonioxKeySaved {
                    HStack {
                        Label(L("Connected"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Spacer()
                        Button(L("Disconnect"), role: .destructive) { removeSonioxKey() }
                            .disabled(sonioxKeyBusy)
                    }
                    DisclosureGroup(L("Soniox usage"), isExpanded: $showSonioxUsage) {
                        sonioxUsageDetails
                    }
                } else {
                    SecureField(L("Soniox API key"), text: $sonioxKeyEntry)
                        .disabled(sonioxKeyBusy)
                    HStack {
                        Button(L("Connect")) { saveSonioxKey() }
                            .buttonStyle(.borderedProminent)
                            .disabled(sonioxKeyBusy || sonioxKeyEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if sonioxKeyBusy {
                            ProgressView().controlSize(.small)
                        }
                        if let sonioxKeyStatus {
                            Label(sonioxKeyStatus, systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                DisclosureGroup(L("Soniox privacy")) {
                    Text(settings.speechSelection == .localWithSonioxMeetings
                         ? L("Dictation stays on your Mac. Meetings still use Soniox.")
                         : L("Soniox streams dictation and meeting audio to the selected region. Meetings recognize individual speakers; microphone and call audio use separate streams. The key stays in protected storage on this Mac."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if settings.dictationEngine != "soniox" {
                DisclosureGroup(L("Model options")) {
                    Toggle(L(settings.dictationEngine == "nemotron"
                        ? "Keep Nemotron ready for live dictation (uses more memory)"
                        : "Keep the speech model loaded (faster, uses more memory)"), isOn: $settings.keepModelLoaded)
                }
            }
        }
    }

    @ViewBuilder private var meetingsPane: some View {
        Section(L("Shortcuts")) {
            ShortcutSettingsRow(target: .meeting)
        }
        Section(L("Recording")) {
            languagePicker("Spoken language", selection: $settings.language)
            if settings.language == "auto" {
                detectionLanguagePicker(selection: $settings.savedMeetingAutoLanguages,
                    suggested: [], engine: settings.asrEngine)
            }
            Toggle(L("Show floating panel"), isOn: $settings.showHUD)
            Toggle(L("Keep raw meeting audio after transcribing"), isOn: $settings.keepRecordings)
        }
        Section(L("Meeting notes")) {
            Toggle(L("Structure meeting notes with AI"), isOn: $settings.cleanMeetings)
            if settings.cleanMeetings {
                Picker(L("Meeting notes model"), selection: $settings.dictationCleanupModel) {
                    Text(L("Local Qwen3 4B")).tag("local")
                    Text("OpenAI GPT-6 Luna").tag("gpt-5-nano")
                }
                Text(settings.dictationCleanupModel == "gpt-5-nano"
                     ? L("Meeting notes use GPT-6 Luna. Dictation is delivered immediately without an AI editing request.")
                     : L("Private local formatting. Requires the optional 2.4 GB model."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settings.dictationCleanupModel == "gpt-5-nano" {
                    if openAIKeySaved {
                        HStack {
                            Label(L("Connected"), systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Spacer()
                            Button(L("Disconnect"), role: .destructive) { removeOpenAIKey() }
                                .disabled(openAIKeyBusy)
                        }
                    } else {
                        SecureField(L("OpenAI API key"), text: $openAIKeyEntry)
                            .disabled(openAIKeyBusy)
                        HStack {
                            Button(L("Connect")) { saveOpenAIKey() }
                                .buttonStyle(.borderedProminent)
                                .disabled(openAIKeyBusy || openAIKeyEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if openAIKeyBusy { ProgressView().controlSize(.small) }
                            if let openAIKeyStatus {
                                Label(openAIKeyStatus, systemImage: "exclamationmark.circle")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    LabeledContent(L("Meeting API price"), value: "$0.10 / 1M input · $0.50 / 1M output tokens")
                        .font(.caption)
                    HStack {
                        Text(L("The key stays in protected storage. If OpenAI is unavailable, dictation keeps the original text and meeting notes keep the raw transcript. Vocaret does not switch to a local model."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Link(L("OpenAI usage"), destination: URL(string: "https://platform.openai.com/usage")!)
                            .font(.caption)
                    }
                }
            }
            if settings.cleanMeetings, settings.dictationCleanupModel == "local" {
                HStack {
                    Image(systemName: model.llmAvailable ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(model.llmAvailable ? Color.green : Color.secondary)
                        .accessibilityHidden(true)
                    Text(model.llmAvailable ? L("llama-server installed") : L("Not installed — run scripts/setup_llm.sh in the project folder"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var generalPane: some View {
        Section(L("Interface")) {
            Picker(L("Interface language"), selection: $settings.uiLanguage) {
                Text(L("System")).tag("system"); Text("English").tag("en"); Text("Čeština").tag("cs")
            }
            Picker(L("Appearance"), selection: $settings.appearance) {
                ForEach(Appearance.options, id: \.id) { option in Text(L(option.title)).tag(option.id) }
            }
        }
        Section(L("Behaviour")) {
            Toggle(L("Pause Spotify / Music while recording, resume after"), isOn: $settings.pauseMedia)
            Toggle(L("Start Vocaret at login"), isOn: $settings.startAtLogin)
                .disabled(!LoginItem.isBundled)
            if !LoginItem.isBundled {
                Text(L("Available when running the built Vocaret.app (scripts/build_app.sh).")).font(.caption).foregroundStyle(.secondary)
            } else if LoginItem.needsApproval {
                HStack {
                    Label(L("macOS is waiting for your approval in System Settings → General → Login Items."),
                          systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    Button(L("Open…")) { LoginItem.openSystemSettings() }.controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder private var vocabularyPane: some View {
        Section(L("Vocabulary")) {
            Text(L("One term per line. Vocaret always spells these your way, and the AI cleanup is told about them.")).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $vocabularyText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 144)
                .accessibilityLabel(L("Vocabulary"))
            HStack {
                Button(L("Save vocabulary")) {
                    Vocabulary.shared.terms = vocabularyText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    Vocabulary.shared.save()
                }
                Text("\(Vocabulary.shared.learnedCorrections.count) \(L("corrections learned automatically"))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var privacyPane: some View {
        Section(L("Permissions")) {
            HStack {
                Image(systemName: model.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(model.accessibilityGranted ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
                Text(model.accessibilityGranted ? L("Accessibility granted — text is typed at your cursor") : L("Accessibility missing — transcripts go to the clipboard"))
                Spacer()
                if !model.accessibilityGranted { Button(L("Fix…")) { _ = Permissions.accessibilityGranted(promptIfNeeded: true); Permissions.openAccessibilitySettings() } }
            }
            Button(L("Open Microphone settings")) { Permissions.openMicrophoneSettings() }
            Button(L("Open System Audio Recording settings")) { Permissions.openAudioCaptureSettings() }
        }
        Section(L("Data")) {
            Toggle(L("Keep a history of dictations on this Mac"), isOn: $settings.keepDictationHistory)
            Text(dataFlowDescription)
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(L("Storage locations")) {
                ForEach(storageLocations, id: \.title) { location in
                    LabeledContent(L(location.title)) {
                        Text(location.url.path).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var storageLocations: [(title: String, url: URL)] {
        [
            ("Dictation history", TranscriptHistory.shared.fileURL),
            ("Meeting transcripts", SettingsStore.shared.meetingsDir),
            ("Models", SettingsStore.shared.modelsDir),
        ]
    }

    private var sonioxUsageDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(L("Soniox spend this month")) {
                if let sonioxUsage {
                    Text(sonioxUsage.formattedCostUSD)
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                } else if sonioxUsageBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let sonioxUsage {
                    Text("\(sonioxUsage.requestCount) \(L("requests")) · \(sonioxUsage.formattedAudioDuration) \(L("audio"))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let sonioxUsageStatus {
                    Label(sonioxUsageStatus, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await refreshSonioxUsage() }
                } label: {
                    Label(L("Refresh usage"), systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
                .disabled(sonioxUsageBusy)
                .help(L("Refresh usage"))
            }
            Text(L("Exact stt-rt-v5 project usage from Soniox for the current UTC month."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func languagePicker(_ title: String, selection: Binding<String>) -> some View {
        Picker(L(title), selection: selection) {
            Text(L("Auto-detect")).tag("auto")
            ForEach(L10n.detectableLanguages, id: \.code) { language in
                Text(language.name).tag(language.code)
            }
            let selected = selection.wrappedValue
            if selected != "auto", !L10n.detectableLanguages.contains(where: { $0.code == selected }) {
                Text(L("Custom: ") + selected).tag(selected)
            }
        }
    }

    private var sonioxSystemLanguages: [String] {
        guard settings.dictationEngine == "soniox" else { return [] }
        let hints = SonioxConfiguration.dictationLanguageHints(selected: "auto", savedAutomatic: nil)
        return hints.strict ? hints.codes : []
    }

    private func detectionLanguagePicker(selection: Binding<[String]?>, suggested: [String], engine: String) -> some View {
        let selected = selection.wrappedValue ?? suggested
        return DisclosureGroup(L("Detection languages")) {
            Text(detectionLanguageDescription(selected, inherited: selection.wrappedValue == nil, engine: engine))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !selected.isEmpty {
                Button(L("All supported languages")) { selection.wrappedValue = [] }
            }
            if !suggested.isEmpty, selection.wrappedValue != nil {
                Button(L("Use macOS preferred languages")) { selection.wrappedValue = nil }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(L10n.detectableLanguages, id: \.code) { language in
                    Toggle(language.name, isOn: Binding(
                        get: { (selection.wrappedValue ?? suggested).contains(language.code) },
                        set: { enabled in
                            var languages = selection.wrappedValue ?? suggested
                            languages.removeAll { $0 == language.code }
                            if enabled { languages.append(language.code) }
                            selection.wrappedValue = languages
                        }
                    )).toggleStyle(.checkbox)
                }
            }
            .padding(.top, 4)
        }
    }

    private func detectionLanguageDescription(_ selected: [String], inherited: Bool, engine: String) -> String {
        if selected.isEmpty {
            return L("Detects any language supported by the speech engine.")
        }
        switch engine {
        case "soniox":
            return inherited
                ? L("Soniox uses your preferred macOS languages to reduce mistakes in Czech dictation.")
                : L("Soniox uses the selected languages as strict recognition hints.")
        case "parakeet":
            return L("Parakeet detects languages automatically. A single selection can help distinguish scripts.")
        default:
            return selected.count == 1
                ? L("Nemotron uses the selected language.")
                : L("Nemotron detects automatically when several languages are selected.")
        }
    }

    private var speechEngineDescription: String {
        if settings.speechSelection == .localWithSonioxMeetings {
            return L("Dictation stays on your Mac. Meetings still use Soniox.")
        }
        switch settings.dictationEngine {
        case "soniox":
            return L("Live words appear while you speak. Audio is processed in your selected Soniox region.")
        case "nemotron":
            return L("Live dictation on this Mac in 25 European languages. Downloads the model on first use.")
        case "parakeet":
            return L("Fast local transcription. Best for plain Czech; mixed English terms may be less accurate.")
        default:
            return ""
        }
    }

    private var dataFlowDescription: String {
        if settings.speechSelection == .localWithSonioxMeetings {
            return settings.cleanMeetings && settings.dictationCleanupModel == "gpt-5-nano"
                ? L("Dictation stays on your Mac. Meeting audio goes to Soniox and meeting notes send transcript text to OpenAI.")
                : L("Dictation stays on your Mac. Meetings still use Soniox.")
        }
        if settings.asrEngine == "soniox", settings.cleanMeetings,
           settings.dictationCleanupModel == "gpt-5-nano" {
            return L("Dictation and meeting audio go to Soniox. Enabled meeting notes send transcript text to OpenAI; dictation has no extra AI request. Saved history remains on this Mac.")
        }
        if settings.asrEngine == "soniox" {
            return L("Dictation and meeting audio go to your selected Soniox region. Saved history and local AI notes remain on this Mac.")
        }
        if settings.cleanMeetings, settings.dictationCleanupModel == "gpt-5-nano" {
            return L("Audio stays on this Mac. Only enabled meeting notes send transcript text to OpenAI; dictation stays local.")
        }
        return L("Local speech engines keep audio on this Mac. See PRIVACY.md for the exact details.")
    }

    private func refreshSonioxKeyStatus() {
        guard !sonioxKeyBusy else { return }
        sonioxKeyBusy = true
        Task { @MainActor in
            defer { sonioxKeyBusy = false }
            do {
                sonioxKeySaved = try await AsyncAPIKeyAccess.shared.load(.soniox) != nil
                sonioxKeyStatus = nil
            } catch {
                sonioxKeySaved = false
                sonioxKeyStatus = error.localizedDescription
            }
        }
    }

    private func saveSonioxKey() {
        guard !sonioxKeyBusy else { return }
        let key = sonioxKeyEntry
        sonioxKeyBusy = true
        Task { @MainActor in
            defer { sonioxKeyBusy = false }
            do {
                try await AsyncAPIKeyAccess.shared.save(key, for: .soniox)
                sonioxKeyEntry = ""
                sonioxKeySaved = true
                sonioxKeyStatus = nil
                model.refreshStatus()
            } catch {
                sonioxKeyStatus = error.localizedDescription
            }
        }
    }

    private func removeSonioxKey() {
        guard !sonioxKeyBusy else { return }
        sonioxKeyBusy = true
        Task { @MainActor in
            defer { sonioxKeyBusy = false }
            do {
                try await AsyncAPIKeyAccess.shared.remove(.soniox)
                sonioxKeyEntry = ""
                sonioxKeySaved = false
                sonioxKeyStatus = nil
                sonioxUsage = nil
                sonioxUsageStatus = nil
                model.refreshStatus()
            } catch {
                sonioxKeyStatus = error.localizedDescription
            }
        }
    }

    private func refreshOpenAIKeyStatus() {
        guard !openAIKeyBusy else { return }
        openAIKeyBusy = true
        Task { @MainActor in
            defer { openAIKeyBusy = false }
            do {
                openAIKeySaved = try await AsyncAPIKeyAccess.shared.load(.openAI) != nil
                openAIKeyStatus = nil
            } catch {
                openAIKeySaved = false
                openAIKeyStatus = error.localizedDescription
            }
        }
    }

    private func saveOpenAIKey() {
        guard !openAIKeyBusy else { return }
        let key = openAIKeyEntry
        openAIKeyBusy = true
        Task { @MainActor in
            defer { openAIKeyBusy = false }
            do {
                try await AsyncAPIKeyAccess.shared.save(key, for: .openAI)
                openAIKeyEntry = ""
                openAIKeySaved = true
                openAIKeyStatus = nil
            } catch {
                openAIKeyStatus = error.localizedDescription
            }
        }
    }

    private func removeOpenAIKey() {
        guard !openAIKeyBusy else { return }
        openAIKeyBusy = true
        Task { @MainActor in
            defer { openAIKeyBusy = false }
            do {
                try await AsyncAPIKeyAccess.shared.remove(.openAI)
                openAIKeyEntry = ""
                openAIKeySaved = false
                openAIKeyStatus = nil
            } catch {
                openAIKeyStatus = error.localizedDescription
            }
        }
    }

    @MainActor
    private func refreshSonioxUsage() async {
        guard sonioxKeySaved, !sonioxUsageBusy else { return }
        sonioxUsageBusy = true
        defer { sonioxUsageBusy = false }
        do {
            guard let apiKey = try await AsyncAPIKeyAccess.shared.load(.soniox) else {
                sonioxUsage = nil
                sonioxUsageStatus = L("API key required")
                return
            }
            let region = SonioxRegion(rawValue: settings.sonioxRegion) ?? .eu
            sonioxUsage = try await SonioxUsageClient().fetchCurrentMonth(apiKey: apiKey, region: region)
            sonioxUsageStatus = nil
        } catch {
            sonioxUsageStatus = error.localizedDescription
        }
    }
}

public extension Notification.Name {
    static let vocaretUILanguageChanged = Notification.Name("VocaretUILanguageChanged")
}

/// Mirror of SettingsStore so SwiftUI bindings work with plain @State.
struct SettingsSnapshot: Equatable {
    var language = SettingsStore.shared.language
    var dictationLanguage = SettingsStore.shared.dictationLanguage
    var savedDictationAutoLanguages = SettingsStore.shared.savedDictationAutoLanguages
    var savedMeetingAutoLanguages = SettingsStore.shared.savedAutoLanguages
    var liveInsertion = SettingsStore.shared.liveInsertion
    var pushToTalk = SettingsStore.shared.pushToTalk
    var showHUD = SettingsStore.shared.showHUD
    var pauseMedia = SettingsStore.shared.pauseMediaWhileRecording
    var appearance = SettingsStore.shared.appearance
    var speechSelection = SettingsStore.shared.speechSelection
    var asrEngine: String { speechSelection.meetingEngine }
    var dictationEngine: String { speechSelection.dictationEngine }
    var sonioxRegion = SettingsStore.shared.sonioxRegion
    var uiLanguage = SettingsStore.shared.uiLanguage
    var cleanDictation = SettingsStore.shared.cleanDictation
    var dictationCleanupModel = SettingsStore.shared.dictationCleanupModel
    var cleanMeetings = SettingsStore.shared.cleanMeetings
    var keepRecordings = SettingsStore.shared.keepRecordings
    var keepDictationHistory = SettingsStore.shared.keepDictationHistory
    var keepModelLoaded = SettingsStore.shared.keepModelLoaded
    var startAtLogin = LoginItem.isEnabled

    /// Write only what the user changed in the form. Writing the whole snapshot
    /// would revert anything toggled elsewhere (menu bar, `defaults`) while the
    /// Settings tab was open — including the appearance and the login item.
    @MainActor
    func apply(changedFrom old: SettingsSnapshot) {
        let s = SettingsStore.shared
        if language != old.language { s.setMeetingLanguage(language) }
        if dictationLanguage != old.dictationLanguage { s.dictationLanguage = dictationLanguage }
        if savedDictationAutoLanguages != old.savedDictationAutoLanguages {
            s.savedDictationAutoLanguages = savedDictationAutoLanguages
        }
        if savedMeetingAutoLanguages != old.savedMeetingAutoLanguages {
            s.setMeetingAutoLanguages(savedMeetingAutoLanguages ?? [])
        }
        if speechSelection != old.speechSelection {
            s.speechSelection = speechSelection
            Task { await Transcriber.shared.selectEngine(asrEngine) }
        } else if dictationEngine == "nemotron", !CaptureState.isActive,
                  dictationLanguage != old.dictationLanguage || savedDictationAutoLanguages != old.savedDictationAutoLanguages {
            Task { await Transcriber.shared.preloadForDictation() }
        }
        if sonioxRegion != old.sonioxRegion { s.sonioxRegion = sonioxRegion }
        if liveInsertion != old.liveInsertion { s.liveInsertion = liveInsertion }
        if pushToTalk != old.pushToTalk { s.pushToTalk = pushToTalk }
        if showHUD != old.showHUD {
            s.showHUD = showHUD
            HUD.shared.setMeetingPanelVisible(showHUD)
        }
        if appearance != old.appearance { Appearance.set(appearance) }
        if pauseMedia != old.pauseMedia { s.pauseMediaWhileRecording = pauseMedia }
        if cleanDictation != old.cleanDictation { s.cleanDictation = cleanDictation }
        if dictationCleanupModel != old.dictationCleanupModel {
            s.dictationCleanupModel = dictationCleanupModel
        }
        if cleanMeetings != old.cleanMeetings { s.cleanMeetings = cleanMeetings }
        if keepRecordings != old.keepRecordings { s.keepRecordings = keepRecordings }
        if keepDictationHistory != old.keepDictationHistory { s.keepDictationHistory = keepDictationHistory }
        if keepModelLoaded != old.keepModelLoaded {
            s.keepModelLoaded = keepModelLoaded
            Task { await Transcriber.shared.applyModelResidencyPreference() }
        }
        if startAtLogin != old.startAtLogin { LoginItem.setEnabled(startAtLogin) }
        if uiLanguage != old.uiLanguage {
            s.uiLanguage = uiLanguage
            NotificationCenter.default.post(name: .vocaretUILanguageChanged, object: nil)
        }
    }
}
