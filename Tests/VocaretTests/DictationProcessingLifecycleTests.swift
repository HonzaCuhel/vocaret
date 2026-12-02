import XCTest
@testable import VocaretCore

@MainActor
final class DictationProcessingLifecycleTests: XCTestCase {
    func testQuitRemovesRecoveryAudioBeforeUncooperativeWorkReturns() async throws {
        let controller = DictationController()
        let recording = try DictationRecoveryRecording()
        try Data([1]).write(to: recording.url)
        let gate = DictationProcessingGate()
        let entered = expectation(description: "processing entered")
        controller.startTranscriptionJob(recovery: recording) { _ in
            entered.fulfill()
            await gate.wait()
        }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(controller.state, .transcribing)
        controller.stopForTermination()
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.path))
        XCTAssertEqual(controller.state, .idle)
        await gate.open()
    }

    func testCancelledOldJobCannotCloseNewProcessingOrDeleteItsAudio() async throws {
        let controller = DictationController()
        let first = try DictationRecoveryRecording()
        let second = try DictationRecoveryRecording()
        try Data([1]).write(to: first.url)
        try Data([2]).write(to: second.url)
        let firstGate = DictationProcessingGate()
        let secondGate = DictationProcessingGate()
        let entered = expectation(description: "first entered")
        let returned = expectation(description: "old operation returned")
        controller.startTranscriptionJob(recovery: first) { _ in
            entered.fulfill()
            await firstGate.wait()
            returned.fulfill()
        }
        await fulfillment(of: [entered], timeout: 1)
        controller.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        controller.startTranscriptionJob(recovery: second) { _ in await secondGate.wait() }
        await firstGate.open()
        await fulfillment(of: [returned], timeout: 1)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(controller.state, .transcribing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
        controller.cancel()
        await secondGate.open()
        HUD.shared.hide(immediately: true)
    }

    func testRecorderShowsDeviceAndNetworkWarnings() {
        let model = RecorderModel()
        model.beginRecording(status: "Live · Soniox", hint: "Stop")
        XCTAssertEqual(model.compactStatusText, L("Listening…"))
        model.statusText = "Audio device changed — press the hotkey to insert"
        XCTAssertEqual(model.compactStatusText, model.statusText)
        model.statusText = "Cloud unavailable · Recording continues locally"
        XCTAssertEqual(model.compactStatusText, model.statusText)
    }
}

private actor DictationProcessingGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async { if !opened { await withCheckedContinuation { continuation = $0 } } }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}
