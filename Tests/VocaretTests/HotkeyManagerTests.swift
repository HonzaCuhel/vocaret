import Carbon.HIToolbox
import XCTest
@testable import VocaretCore

final class HotkeyManagerTests: XCTestCase {
    @MainActor
    func testRepeatedCarbonPressesDoNotToggleARecordingOff() async throws {
        let id: UInt32 = 10_001
        var presses = 0
        try HotkeyManager.shared.register(
            id: id,
            keyCode: UInt32(kVK_F20),
            modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey),
            handler: { presses += 1 }
        )
        defer { HotkeyManager.shared.unregister(id: id) }
        try sendHotkeyEvent(id: id, released: false)
        try sendHotkeyEvent(id: id, released: false)
        try sendHotkeyEvent(id: id, released: false)
        // Carbon dispatches the application handler onto the main queue.
        await drainMainQueue()
        XCTAssertEqual(presses, 1, "A held shortcut must cause one toggle, regardless of repeated press events")
    }

    @MainActor
    func testQuickTapThenSecondPressStillToggles() async throws {
        let id: UInt32 = 10_002
        var presses = 0
        var releases = 0
        try HotkeyManager.shared.register(
            id: id,
            keyCode: UInt32(kVK_F20),
            modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey),
            handler: { presses += 1 },
            onRelease: { releases += 1 }
        )
        defer { HotkeyManager.shared.unregister(id: id) }
        try sendHotkeyEvent(id: id, released: false)
        try sendHotkeyEvent(id: id, released: true)
        try sendHotkeyEvent(id: id, released: true)
        try sendHotkeyEvent(id: id, released: false)
        await drainMainQueue()
        XCTAssertEqual(presses, 2)
        XCTAssertEqual(releases, 1, "Duplicate release delivery must not turn a short tap into a later hold release")
    }

    @MainActor
    func testDelayedCarbonDeliveryPreservesActualTapDuration() async throws {
        let id: UInt32 = 10_003
        var gesture = DictationGestureState()
        try HotkeyManager.shared.registerTimed(id: id, keyCode: UInt32(kVK_F20),
            modifiers: UInt32(controlKey | optionKey),
            handler: { gesture.begin(at: $0) }, onRelease: { gesture.release(at: $0) })
        defer { HotkeyManager.shared.unregister(id: id) }

        let physicalPress = GetCurrentEventTime() - 2
        try sendHotkeyEvent(id: id, released: false, at: physicalPress)
        await drainMainQueue()
        XCTAssertTrue(gesture.isHeld)
        // Simulate the main queue being occupied by microphone startup when
        // the release event arrives.
        try await Task.sleep(for: .milliseconds(400))
        try sendHotkeyEvent(id: id, released: true, at: physicalPress + 0.1)
        await drainMainQueue()
        XCTAssertTrue(gesture.wasReleased)
        XCTAssertEqual(gesture.heldDuration(at: GetCurrentEventTime()), 0.1, accuracy: 0.001)
    }

    @MainActor
    func testFailedReplacementKeepsThePreviousGlobalShortcut() async throws {
        let id: UInt32 = 10_004
        let occupiedID: UInt32 = 10_005
        let modifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        var previousPresses = 0
        try HotkeyManager.shared.register(id: id, keyCode: UInt32(kVK_F19), modifiers: modifiers) {
            previousPresses += 1
        }
        defer { HotkeyManager.shared.unregister(id: id) }
        try HotkeyManager.shared.register(id: occupiedID, keyCode: UInt32(kVK_F18), modifiers: modifiers) {}
        defer { HotkeyManager.shared.unregister(id: occupiedID) }

        XCTAssertThrowsError(try HotkeyManager.shared.register(
            id: id, keyCode: UInt32(kVK_F18), modifiers: modifiers, handler: { XCTFail("Conflicting chord activated") }
        ))
        try sendHotkeyEvent(id: id, released: false)
        await drainMainQueue()
        XCTAssertEqual(previousPresses, 1)
    }

    @MainActor
    func testRecordingAnExistingShortcutSuppressesTheWholePress() async throws {
        let manager = HotkeyManager.shared
        let id = HotkeyID.dictation
        let modifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        var captures = 0
        var presses = 0
        var releases = 0
        try manager.register(id: id, keyCode: UInt32(kVK_F20), modifiers: modifiers,
            handler: { presses += 1 }, onRelease: { releases += 1 })
        defer {
            manager.shortcutRecorder = nil
            manager.unregister(id: id)
        }
        manager.shortcutRecorder = (UUID(), { chord in
            XCTAssertEqual(chord, ShortcutChord(keyCode: UInt32(kVK_F20), modifiers: modifiers))
            captures += 1
            manager.shortcutRecorder = nil
            return true
        }, {})
        try sendHotkeyEvent(id: id, released: false)
        try sendHotkeyEvent(id: id, released: false)
        try sendHotkeyEvent(id: id, released: true)
        await drainMainQueue()
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(presses, 0)
        XCTAssertEqual(releases, 0)

        try sendHotkeyEvent(id: id, released: false)
        await drainMainQueue()
        XCTAssertEqual(presses, 1)
    }

    func testLongHoldIgnoresRepeatedPressesAndFalseReleases() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        // Ninety seconds at the hardware watcher's 50 ms interval.
        for sample in 1...1_800 {
            let time = Double(sample) / 20
            XCTAssertFalse(state.press(keyIsDown: true, at: time))
            XCTAssertNil(state.carbonRelease(keyIsDown: true, at: time))
            XCTAssertNil(state.poll(keyIsDown: true, at: time))
        }
        XCTAssertEqual(state.carbonRelease(keyIsDown: false, at: 91), 91)
        XCTAssertFalse(state.release(at: 91))
        XCTAssertTrue(state.press(keyIsDown: true, at: 92))
    }

    func testPhysicalReleaseRecoversWhenCarbonAndEventMonitorsMissIt() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        XCTAssertNil(state.poll(keyIsDown: true, at: 0.33))
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.38))
        XCTAssertEqual(state.poll(keyIsDown: false, at: 0.43), 0.33,
                       "Polling latency must not move a tap across the 350 ms hold threshold")
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.48))
        XCTAssertTrue(state.press(keyIsDown: true, at: 1), "A missed release must not make the next tap unresponsive")
    }

    func testOneTransientHardwareSampleDoesNotEndTheHold() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.05))
        XCTAssertNil(state.poll(keyIsDown: true, at: 0.1))
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.15))
        XCTAssertNil(state.poll(keyIsDown: true, at: 0.16))
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.2))
        XCTAssertEqual(state.poll(keyIsDown: false, at: 0.25), 0.16)
    }

    func testOldReleaseCannotEndNewPress() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: false, at: 2))
        XCTAssertNil(state.carbonRelease(keyIsDown: false, at: 1))
        XCTAssertTrue(state.isPressed)
        XCTAssertEqual(state.carbonRelease(keyIsDown: false, at: 3), 3)
    }

    func testDelayedModifierReleaseCannotShortenTheTriggerHold() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        XCTAssertNil(state.poll(keyIsDown: true, at: 0.55))
        XCTAssertEqual(state.carbonRelease(keyIsDown: false, at: 0.1), 0.55)
        XCTAssertFalse(state.release(at: 0.6))
    }

    func testTriggerKeyUpAllowsFastRetap() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        XCTAssertNil(state.carbonRelease(keyIsDown: true, at: 0.1))
        XCTAssertTrue(state.release(at: 0.1))
        XCTAssertTrue(state.press(keyIsDown: true, at: 0.15))
    }

    func testObservedReleaseCanRearmBeforeASecondPoll() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.1))
        XCTAssertNil(state.releaseBeforeNewPress(at: 0.08), "An older repeating event must not become a new press")
        XCTAssertEqual(state.releaseBeforeNewPress(at: 0.12), 0)
        XCTAssertTrue(state.press(keyIsDown: true, at: 0.12))
    }

    func testCarbonReleaseRearmsFastTapWhenKeyUpMonitorIsUnavailable() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: true, at: 0))
        XCTAssertEqual(state.carbonRelease(keyIsDown: false, at: 0.1), 0.1)
        XCTAssertTrue(state.press(keyIsDown: true, at: 0.12))
    }

    func testUnobservedHardwareDoesNotManufactureARelease() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: false, at: 0))
        for sample in 1...20 {
            XCTAssertNil(state.poll(keyIsDown: false, at: Double(sample) / 20))
        }
        XCTAssertEqual(state.carbonRelease(keyIsDown: false, at: 2), 2)
    }

    func testHardwareWatchArmsWhenTheKeyBecomesObservable() {
        var state = HotkeyPressState()
        XCTAssertTrue(state.press(keyIsDown: false, at: 0))
        XCTAssertNil(state.poll(keyIsDown: true, at: 0.05))
        XCTAssertNil(state.poll(keyIsDown: false, at: 0.1))
        XCTAssertEqual(state.poll(keyIsDown: false, at: 0.15), 0.05)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func sendHotkeyEvent(id: UInt32, released: Bool, at time: TimeInterval = 0) throws {
        var event: EventRef?
        let kind = released ? kEventHotKeyReleased : kEventHotKeyPressed
        let createStatus = CreateEvent(
            nil, OSType(kEventClassKeyboard), UInt32(kind), time,
            EventAttributes(kEventAttributeUserEvent), &event
        )
        guard createStatus == noErr, let event else {
            throw HotkeyError.registrationFailed(createStatus)
        }
        defer { ReleaseEvent(event) }
        var hotKeyID = EventHotKeyID(signature: OSType(0x5643_5254), id: id)
        let parameterStatus = SetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size, &hotKeyID
        )
        guard parameterStatus == noErr else { throw HotkeyError.registrationFailed(parameterStatus) }
        let status = SendEventToEventTarget(event, GetEventDispatcherTarget())
        guard status == noErr else { throw HotkeyError.registrationFailed(status) }
    }
}
