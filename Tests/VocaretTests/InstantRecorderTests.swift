import XCTest
import AppKit
@testable import VocaretCore

@MainActor
final class InstantRecorderTests: XCTestCase {
    func testRecorderCannotTakeKeyboardFocusFromTheTarget() throws {
        let hud = HUD.shared
        defer { hud.hide() }
        hud.beginDictation(status: "Preparing", hint: "Esc")
        let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.nonactivatingPanel) })
        XCTAssertFalse(panel.canBecomeKey, "Live feedback must not take the target field's caret")
    }

    func testHotkeyRecorderIgnoresLegacyHiddenOverlayPreference() {
        let hud = HUD.shared
        let previous = SettingsStore.shared.showHUD
        SettingsStore.shared.showHUD = false
        defer { hud.hide(); SettingsStore.shared.showHUD = previous }
        hud.beginDictation(status: "Preparing", hint: "Esc")
        XCTAssertTrue(hud.isPanelVisible)
        XCTAssertFalse(SettingsStore.shared.showHUD, "Starting dictation must not rewrite preferences")
        hud.beginRecording(status: "Listening", hint: "Stop", level: { 0 })
        hud.updatePartial("Dobrý den. Then check the export.")
        hud.beginTranscribing(status: "Processing", hint: "Esc")
        XCTAssertTrue(hud.isPanelVisible)
        XCTAssertEqual(hud.model.partialText, "Dobrý den. Then check the export.")
        hud.hide()
        XCTAssertFalse(hud.isPanelVisible)
        hud.beginDictation(status: "Next dictation", hint: "Esc")
        XCTAssertTrue(hud.isPanelVisible)
    }

    func testMeetingAndDictationShareBoundedPanelWithoutRetainingPriorText() {
        let hud = HUD.shared
        let previous = SettingsStore.shared.showHUD
        SettingsStore.shared.showHUD = true
        defer { hud.hide(); SettingsStore.shared.showHUD = previous }
        hud.beginPreparing(status: "Preparing meeting", hint: "Esc")
        hud.beginRecording(status: "Recording meeting", hint: "Stop", level: { 0 })
        hud.updatePartial(String(repeating: "Latest meeting caption ", count: 500))
        XCTAssertLessThanOrEqual(hud.panelSize.height, 176)
        XCTAssertEqual(hud.panelSize.width, RecorderTranscriptPresentation.panelWidth)

        hud.hide()
        hud.beginDictation(status: "Preparing microphone", hint: "Esc")
        XCTAssertEqual(hud.model.partialText, "")
        XCTAssertEqual(hud.panelSize.height, 86)
    }
}
