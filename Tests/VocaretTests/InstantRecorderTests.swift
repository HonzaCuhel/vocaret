import XCTest
import AppKit
@testable import VocaretCore

@MainActor
final class InstantRecorderTests: XCTestCase {
    func testStartingDictationResignsExistingCompanionKeyboardFocus() throws {
        let hud = HUD.shared
        let previousHUD = SettingsStore.shared.showHUD
        defer { hud.hide(immediately: true); SettingsStore.shared.showHUD = previousHUD }
        hud.showCompanion()
        let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.nonactivatingPanel) })
        panel.makeKey()
        XCTAssertTrue(panel.isKeyWindow, "Fixture must begin with an editing companion")
        hud.beginDictation(status: "Preparing", hint: "Esc")
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.isKeyWindow, "A reused editing panel must release its existing focus")
    }

    func testRecorderCannotTakeKeyboardFocusFromTheTarget() throws {
        let hud = HUD.shared
        defer { hud.hide(immediately: true) }
        hud.beginDictation(status: "Preparing", hint: "Esc")
        let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.nonactivatingPanel) })
        XCTAssertFalse(panel.canBecomeKey, "Live feedback must not take the target field's caret")
    }

    func testHotkeyRecorderIgnoresLegacyHiddenOverlayPreference() {
        let hud = HUD.shared
        let previous = SettingsStore.shared.showHUD
        SettingsStore.shared.showHUD = false
        defer { hud.hide(immediately: true); SettingsStore.shared.showHUD = previous }
        hud.beginDictation(status: "Preparing", hint: "Esc")
        XCTAssertTrue(hud.isPanelVisible)
        XCTAssertTrue(hud.isCompactRecorder)
        XCTAssertFalse(SettingsStore.shared.showHUD, "Starting dictation must not rewrite preferences")
        hud.beginRecording(status: "Listening", hint: "Stop", reopen: false, level: { 0 })
        hud.updatePartial("Dobrý den. Then check the export.")
        hud.beginTranscribing(status: "Processing", hint: "Esc")
        XCTAssertTrue(hud.isPanelVisible)
        XCTAssertTrue(hud.isCompactRecorder)
        XCTAssertEqual(hud.model.partialText, "Dobrý den. Then check the export.")
        hud.hide(immediately: true)
        XCTAssertFalse(hud.isPanelVisible)
        hud.beginDictation(status: "Next dictation", hint: "Esc")
        XCTAssertTrue(hud.isPanelVisible)
    }

    func testCompactRecorderDoesNotInheritExpandedMeetingSize() {
        let hud = HUD.shared
        let oldMode = CompanionModel.shared.mode
        let oldExpanded = CompanionModel.shared.expanded
        CompanionModel.shared.mode = .meeting
        CompanionModel.shared.expanded = true
        defer {
            hud.hide(immediately: true)
            CompanionModel.shared.mode = oldMode
            CompanionModel.shared.expanded = oldExpanded
        }
        hud.beginDictation(status: "Preparing", hint: "Esc")
        hud.updatePartial(String(repeating: "Tohle je dlouhý živý přepis bez teček ", count: 500))
        XCTAssertTrue(hud.isCompactRecorder)
        XCTAssertLessThanOrEqual(hud.panelSize.height, 200)
        XCTAssertLessThanOrEqual(hud.panelSize.width, 440)
        hud.hide(immediately: true)
        XCTAssertEqual(hud.model.partialText, "")
    }
}
