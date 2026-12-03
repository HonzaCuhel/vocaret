import XCTest
@testable import VocaretCore

final class MediaPauserTests: XCTestCase {
    func testImmediateStopResumesOnlyThePlayerWePaused() async {
        let fixture = MediaPlayerFixture(state: "playing")
        let pauser = fixture.pauser()
        pauser.pauseIfPlaying()
        let resumed = await withCheckedContinuation { continuation in
            pauser.resumeIfPaused { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(resumed.map(\.name), ["Spotify"])
        XCTAssertEqual(fixture.state, "playing")
        let again = await withCheckedContinuation { continuation in
            pauser.resumeIfPaused { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(again.isEmpty)
    }

    func testPreferenceOffLeavesPlayingMusicAlone() async {
        let fixture = MediaPlayerFixture(state: "playing")
        let pauser = fixture.pauser(enabled: false)
        let paused = await withCheckedContinuation { continuation in
            pauser.pauseIfPlaying { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(paused.isEmpty)
        XCTAssertEqual(fixture.state, "playing")
    }

    func testAlreadyPausedMusicDoesNotStartAfterDictation() async {
        let fixture = MediaPlayerFixture(state: "paused")
        let pauser = fixture.pauser()
        pauser.pauseIfPlaying()
        let resumed = await withCheckedContinuation { continuation in
            pauser.resumeIfPaused { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(fixture.state, "paused")
    }

    func testMusicStoppedByUserIsNotRestarted() async {
        let fixture = MediaPlayerFixture(state: "playing")
        let pauser = fixture.pauser()
        _ = await withCheckedContinuation { continuation in
            pauser.pauseIfPlaying { continuation.resume(returning: $0) }
        }
        fixture.state = "stopped"
        let resumed = await withCheckedContinuation { continuation in
            pauser.resumeIfPaused { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(fixture.state, "stopped")
    }
}

private final class MediaPlayerFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String
    var state: String {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
    init(state: String) { value = state }
    func pauser(enabled: Bool = true) -> MediaPauser {
        MediaPauser(runningApps: { [MediaPauser.Player(name: "Spotify", bundleID: "com.spotify.client")] },
            permission: { _ in 0 }, execute: { [self] script in
                if script.contains("if player state is playing") {
                    if state == "playing" { state = "paused"; return "paused" }
                    return "not-playing"
                }
                if state == "stopped" { return "stopped" }
                state = "playing"
                return "playing"
            }, shouldPauseMedia: { enabled })
    }
}
