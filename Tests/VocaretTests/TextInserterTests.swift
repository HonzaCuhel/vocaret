import XCTest
@testable import VocaretCore

@MainActor
final class TextInserterTests: XCTestCase {
    func testHeldModifiersTimeOutWithoutBeingTreatedAsReleased() async {
        let released = await TextInserter.waitForModifiersReleased(timeout: .milliseconds(25), anyDown: { true })
        XCTAssertFalse(released)
    }

    func testReleasedModifiersAllowPaste() async {
        let released = await TextInserter.waitForModifiersReleased(timeout: .zero, anyDown: { false })
        XCTAssertTrue(released)
    }

    func testCancellingTheModifierWaitDoesNotKeepPolling() async {
        var polls = 0
        let started = expectation(description: "modifier polling started")
        let task = Task {
            await TextInserter.waitForModifiersReleased(timeout: .seconds(1)) {
                polls += 1
                if polls == 1 { started.fulfill() }
                return true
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
