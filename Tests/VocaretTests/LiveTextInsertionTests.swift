import XCTest
@testable import VocaretCore

@MainActor
final class LiveTextInsertionTests: XCTestCase {
    func testRevisesOnlyTheChangedSuffixUsingUTF16Locations() {
        let edit = DictationEdit(start: 3, previous: "Čau 🦋 World", text: "Čau 🦋 Honzo")
        XCTAssertEqual(edit.range, NSRange(location: 10, length: 5))
        XCTAssertEqual(edit.replacement, "Honzo")
        let folded = DictationEdit(start: 0, previous: "e\u{301}", text: "é!")
        XCTAssertEqual(folded.range, NSRange(location: 0, length: 2))
        XCTAssertEqual(folded.replacement, "é!")
    }

    func testShorterHypothesisAndEmojiAreRemovedAsWholeCharacters() {
        let edit = DictationEdit(start: 6, previous: "OK 👩🏽‍💻", text: "OK")
        XCTAssertEqual(edit.range, NSRange(location: 8, length: " 👩🏽‍💻".utf16.count))
        XCTAssertEqual(edit.replacement, "")
    }

    func testNoPreviewLeavesOneNormalInsertionForTheFinalTranscript() async {
        let field = TestField()
        let insertion = LiveTextInsertion(field: field)
        insertion.preview("   ")
        insertion.preview("skip\nmultiline")
        await Task.yield()
        let outcome = await insertion.finish("Hello.")
        XCTAssertNil(outcome)
        XCTAssertTrue(field.writes.isEmpty)
    }

    func testCoalescesRevisionsAndReconcilesFinalWithoutDuplicateInsertion() async {
        let field = TestField()
        let insertion = LiveTextInsertion(field: field)
        insertion.preview("Zítra")
        insertion.preview("Zítra bude")
        await field.waitForWrite()
        XCTAssertEqual(field.value, "Zítra bude")
        insertion.stopPreviews()
        insertion.preview("late packet")
        let outcome = await insertion.finish("Zítra bude meeting.")
        XCTAssertTrue(outcome?.didInsert == true)
        insertion.cancel()
        await Task.yield()
        XCTAssertEqual(field.writes, ["Zítra bude", "Zítra bude meeting."])
    }

    func testChangeOrManualEditStopsAllFurtherWritesIncludingRollback() async {
        for moved in [true, false] {
            let field = TestField()
            let insertion = LiveTextInsertion(field: field)
            insertion.preview("První")
            await field.waitForWrite()
            if moved { field.focused = false } else { field.value += " ručně" }
            let expected = field.value
            let outcome = await insertion.finish("Nová slova.")
            XCTAssertEqual(outcome, .pasteUnconfirmed)
            insertion.cancel()
            await Task.yield()
            XCTAssertEqual(field.value, expected)
            XCTAssertEqual(field.writes, ["První"])
        }
    }

    func testCancelRemovesOnlyVerifiedDraftEvenDuringAnOutstandingWrite() async {
        let field = TestField()
        field.pause = true
        let insertion = LiveTextInsertion(field: field)
        insertion.preview("První")
        await field.waitForWrite()
        insertion.preview("První druhá")
        insertion.cancel()
        field.pause = false
        field.resume?.resume()
        await field.waitForWrite(count: 2)
        XCTAssertEqual(field.writes, ["První", ""])
    }

    func testUnacknowledgedWriteNeverTriggersSecondDelivery() async {
        let field = TestField()
        field.acknowledge = false
        let insertion = LiveTextInsertion(field: field)
        insertion.preview("Ano")
        await field.waitForWrite()
        let outcome = await insertion.finish("Ano.")
        XCTAssertEqual(outcome, .pasteUnconfirmed)
        XCTAssertEqual(field.writes, ["Ano"])
    }
}

@MainActor
private final class TestField: LiveTextField {
    var value = ""
    var writes: [String] = []
    var focused = true
    var acknowledge = true
    var pause = false
    var resume: CheckedContinuation<Void, Never>?

    func replace(_ previous: String, with text: String) async -> Bool {
        guard focused, value == previous else { return false }
        value = text
        writes.append(text)
        if pause { await withCheckedContinuation { resume = $0 } }
        return acknowledge
    }

    func waitForWrite(count: Int = 1) async {
        let ready = await TextInserter.waitUntil(timeout: .seconds(1)) { writes.count >= count }
        XCTAssertTrue(ready)
    }
}
