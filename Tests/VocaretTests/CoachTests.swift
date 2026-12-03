import XCTest
@testable import VocaretCore

final class CoachTests: XCTestCase {
    private func rec(_ text: String, seconds: Double = 10) -> DictationRecord {
        DictationRecord(date: Date(), text: text, recordingSeconds: seconds, transcriptionSeconds: 0.5, model: "t")
    }

    func testEveryLibraryEntryHasAResolvableLookingURL() {
        for book in SpeechCoach.library {
            XCTAssertNotNil(URL(string: book.url), book.title)
            XCTAssertTrue(book.url.hasPrefix("https://"), book.title)
            if let cz = book.czechURL { XCTAssertTrue(cz.hasPrefix("https://"), book.title) }
        }
    }

    func testReportCarriesLinksAndReasonsWhenAWeaknessTriggers() async {
        // 25-word run-on sentences → concision/structure focus with a reason.
        let long = Array(repeating: "slovo", count: 25).joined(separator: " ") + "."
        let records = (0..<10).map { _ in rec(long) }
        let report = await SpeechCoach.report(records: records, days: 14, generate: nil)
        XCTAssertEqual(report.books.count, 3)
        for book in report.books { XCTAssertFalse(book.url.isEmpty, book.title) }
        XCTAssertTrue(report.books.contains { $0.pickedBecause != nil }, "at least one pick should say why")
    }

    func testCzechSpeakerGetsCzechBooksFirstForTheSameFocus() async {
        let long = Array(repeating: "věta", count: 25).joined(separator: " ") + "."
        let report = await SpeechCoach.report(records: (0..<10).map { _ in rec(long) }, days: 14, languageCode: "cs", generate: nil)
        // Structure focus: Kraus (Czech) should outrank Winston for a Czech speaker.
        let titles = report.books.map(\.title)
        XCTAssertTrue(titles.contains("Rétorika a řečová kultura"), "\(titles)")
    }

    func testTipsFollowAppLanguageInsteadOfDictatedLanguage() async {
        let english = await SpeechCoach.report(records: [rec("Příliš žluťoučký kůň.")], languageCode: "en")
        let czech = await SpeechCoach.report(records: [rec("A quick brown fox.")], languageCode: "cs")

        XCTAssertEqual(english.languageCode, "en")
        XCTAssertTrue(english.observations[0].hasPrefix("Sentences are very short"))
        XCTAssertEqual(czech.languageCode, "cs")
        XCTAssertTrue(english.fallbackTip?.contains("because") == true)
        XCTAssertTrue(czech.fallbackTip?.contains("protože") == true)
        XCTAssertTrue(czech.observations[0].hasPrefix("Věty jsou velmi krátké"))
        XCTAssertTrue(czech.books.contains { $0.why.contains("mluvit") || $0.why.contains("myšlenku") })
    }

    func testCoachRejectsClearlyWrongLanguageFromTheLocalModel() async {
        let english = String(repeating: "A quick brown fox jumps over the lazy dog. ", count: 10)
        let report = await SpeechCoach.report(records: [rec(english)], languageCode: "cs") { system, _ in
            XCTAssertTrue(system.contains("in Czech"))
            return "Speak more slowly when introducing a new topic, and leave a short pause before the main point."
        }

        XCTAssertNil(report.advice)
        XCTAssertNotNil(report.fallbackTip)
    }

    func testCoachStillLoadsReportsSavedBeforeLanguageWasRecorded() async throws {
        let report = await SpeechCoach.report(records: [rec("Hello, there.")], languageCode: "en")
        let data = try JSONEncoder().encode(report)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "languageCode")
        json.removeValue(forKey: "fallbackTip")
        let oldReport = try JSONDecoder().decode(CoachReport.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(oldReport.languageCode)
        XCTAssertNil(oldReport.fallbackTip)
        XCTAssertEqual(oldReport.observations, report.observations)
    }

    func testSystemLanguageResolvesThroughTheAppLocalizations() {
        XCTAssertEqual(L10n.resolvedLanguageCode(setting: "system", preferredLanguage: "cs-CZ"), "cs")
        XCTAssertEqual(L10n.resolvedLanguageCode(setting: "system", preferredLanguage: "de-DE"), "en")
        XCTAssertEqual(L10n.resolvedLanguageCode(setting: "en", preferredLanguage: "cs-CZ"), "en")
        XCTAssertEqual(L10n.resolvedLanguageCode(setting: "cs", preferredLanguage: "en-US"), "cs")
    }

    func testBookChoiceParserOnlyAcceptsListedTitles() {
        let shortlist = Array(SpeechCoach.library.prefix(4))
        let text = """
        - The Pyramid Principle :: Say the conclusion first when you brief Codex.
        Some Invented Book :: nonsense
        On Writing Well :: You repeat "vlastně" a lot.
        """
        let parsed = SpeechCoach.parseBookChoice(text, from: shortlist)
        XCTAssertEqual(parsed.map(\.book.title), ["The Pyramid Principle", "On Writing Well"])
        XCTAssertEqual(parsed[0].reason, "Say the conclusion first when you brief Codex.")
    }
}
