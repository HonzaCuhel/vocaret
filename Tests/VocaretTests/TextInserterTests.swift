import XCTest
import ApplicationServices
@testable import VocaretCore

@MainActor
final class TextInserterTests: XCTestCase {
    func testCapturedFocusRejectsADifferentElementInTheSameApp() {
        let field = AXUIElementCreateApplication(91)
        let first = TextInsertionTarget(pid: 91, element: field, appName: "Editor")
        XCTAssertTrue(first.stillMatches(.init(pid: 91, element: field, appName: "Editor")))
        XCTAssertFalse(first.stillMatches(.init(pid: 91, element: AXUIElementCreateSystemWide(), appName: "Editor")))
        XCTAssertFalse(first.stillMatches(.init(pid: 91, element: nil, appName: "Editor")))
    }

    func testMissingOriginalFieldCannotConfirmTheInsertionTarget() {
        let first = TextInsertionTarget(pid: 91, element: nil, appName: "Browser")
        XCTAssertFalse(first.stillMatches(.init(pid: 91, element: nil, appName: "Browser")))
        XCTAssertFalse(first.stillMatches(.init(pid: 92, element: nil, appName: "Editor")))
    }

    func testHeldModifiersTimeOutWithoutBeingTreatedAsReleased() async {
        let released = await TextInserter.waitUntil(timeout: .milliseconds(25)) { false }
        XCTAssertFalse(released)
    }

    func testReleasedModifiersAllowPaste() async {
        let released = await TextInserter.waitUntil(timeout: .zero) { true }
        XCTAssertTrue(released)
    }

    func testCancellingTheModifierWaitDoesNotKeepPolling() async {
        var polls = 0
        let started = expectation(description: "modifier polling started")
        let task = Task {
            await TextInserter.waitUntil(timeout: .seconds(1)) {
                polls += 1
                if polls == 1 { started.fulfill() }
                return false
            }
        }
        await fulfillment(of: [started], timeout: 1)
        let pollsAtCancellation = polls
        task.cancel()
        let released = await task.value
        XCTAssertFalse(released)
        XCTAssertEqual(polls, pollsAtCancellation)
    }
}
