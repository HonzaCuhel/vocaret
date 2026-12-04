import AppKit
import Combine
import Foundation

/// One meeting transcript file on disk.
public struct MeetingFile: Identifiable, Equatable, Sendable {
    public var id: URL { url }
    public var url: URL
    public var date: Date
    public var title: String
    public var preview: String
    public var wordCount: Int
}

/// Observable state for the main window. Everything it shows derives from
/// TranscriptHistory, the meetings folder, SettingsStore and the coach.
@MainActor
public final class AppModel: ObservableObject {
    public static let shared = AppModel()

    @Published public private(set) var records: [DictationRecord] = []
    @Published public private(set) var stats = DashboardStats()
    @Published public private(set) var meetings: [MeetingFile] = []
    @Published public private(set) var coachReport: CoachReport?
    @Published public private(set) var coachRunning = false
    @Published public var accessibilityGranted = false
    @Published public var llmAvailable = false
    @Published public var speechEngineReady = false
    @Published public var selectedSection: MainSection = .dashboard

    @Published public var meetingState: MeetingController.State = .idle
    @Published public var meetingStartedAt: Date?
    @Published public var liveMeetingTurns: [MergedTurn] = []
    @Published public var meetingStatus = ""
    public var toggleMeeting: (() -> Void)?
    private var meetingsRefreshTask: Task<Void, Never>?

    private var listenerToken: UUID?
    private var savedCoachReport: CoachReport?
    private var coachURL: URL { SettingsStore.shared.appSupportDir.appendingPathComponent("coach-report.json") }

    private init() {
        records = TranscriptHistory.shared.all
        stats = DashboardStats.compute(records: records)
        listenerToken = TranscriptHistory.shared.addListener { [weak self] all in
            Task { @MainActor in
                self?.records = all.reversed()
                self?.stats = DashboardStats.compute(records: all)
            }
        }
        loadCoachReport()
        refreshMeetings()
        refreshStatus()
    }

    // MARK: - Status

    public func refreshStatus() {
        accessibilityGranted = Permissions.accessibilityGranted(promptIfNeeded: false)
        llmAvailable = LLMCleaner.serverBinaryPresent()
        Task {
            let settings = SettingsStore.shared
            let target = ModelLifecyclePolicy.preloadTarget(engine: settings.dictationEngine)
            let preloads = ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: settings.dictationEngine,
                keepLoaded: settings.keepModelLoaded)
            speechEngineReady = target != .none && !preloads
                ? true
                : await Transcriber.shared.isReady
        }
    }

    // MARK: - History

    public func delete(_ record: DictationRecord) {
        TranscriptHistory.shared.delete(id: record.id)
    }

    public func clearHistory() {
        TranscriptHistory.shared.clear()
    }

    public func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - Meetings

    public func refreshMeetings() {
        let dir = SettingsStore.shared.meetingsDir
        meetingsRefreshTask?.cancel()
        meetingsRefreshTask = Task {
            let loaded = await Task.detached(priority: .utility) {
                Self.readMeetings(in: dir)
            }.value
            guard !Task.isCancelled else { return }
            meetings = loaded
        }
    }

    nonisolated private static func readMeetings(in dir: URL) -> [MeetingFile] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { $0.pathExtension == "md" }
            .compactMap { url -> MeetingFile? in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                let firstLine = text.split(separator: "\n").first.map(String.init) ?? url.lastPathComponent
                let title = firstLine.hasPrefix("# ") ? String(firstLine.dropFirst(2)) : firstLine
                let body = text.split(separator: "\n").dropFirst().joined(separator: " ")
                let preview = String(body.prefix(140)).trimmingCharacters(in: .whitespaces)
                return MeetingFile(url: url, date: date, title: title, preview: preview, wordCount: DictationRecord.wordCount(of: text))
            }
            .sorted { $0.date > $1.date }
    }

    public func meetingText(_ meeting: MeetingFile) -> String {
        (try? String(contentsOf: meeting.url, encoding: .utf8)) ?? ""
    }

    public func reveal(_ meeting: MeetingFile) {
        NSWorkspace.shared.activateFileViewerSelecting([meeting.url])
    }

    // MARK: - Coach

    public func runCoach(days: Int = 14) {
        guard !coachRunning else { return }
        coachRunning = true
        let records = self.records
        let languageCode = L10n.languageCode
        Task {
            let report = await SpeechCoach.report(records: records, days: days, languageCode: languageCode) { system, user in
                await LLMCleaner.shared.generate(system: system, user: user)
            }
            self.coachReport = report
            self.coachRunning = false
            self.saveCoachReport(report)
            await self.refreshCoachLanguage()
        }
    }

    func refreshCoachLanguage() async {
        let languageCode = L10n.languageCode
        guard let previous = coachReport, previous.languageCode != languageCode else { return }
        if savedCoachReport?.languageCode == languageCode {
            coachReport = savedCoachReport
            return
        }
        // A language switch updates the local metrics and tip without rerunning
        // the optional model. The original generated report stays on disk.
        let localized = await SpeechCoach.report(records: records, days: previous.periodDays, languageCode: languageCode)
        guard !Task.isCancelled, coachReport == previous, L10n.languageCode == languageCode else { return }
        coachReport = localized
    }

    private func loadCoachReport() {
        guard let data = try? Data(contentsOf: coachURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        savedCoachReport = try? decoder.decode(CoachReport.self, from: data)
        coachReport = savedCoachReport
    }

    private func saveCoachReport(_ report: CoachReport) {
        savedCoachReport = report
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        try? encoder.encode(report).write(to: coachURL, options: .atomic)
    }
}
