import XCTest
@testable import VocaretCore

@MainActor
final class DictationCloudStartupTests: XCTestCase {
    func testInterruptedMicrophoneDuringStartupKeepsItsWarningAfterConnectionFails() async throws {
        let settings = SettingsStore.shared
        let oldEngine = settings.asrEngine
        let oldPause = settings.pauseMediaWhileRecording
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        CompanionModel.shared.capturing = false
        let microphone = StartupMicrophone()
        microphone.interruptDuringStart = true
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in RejectedStartupSession() }, loadSonioxKey: { "synthetic" })
        defer {
            controller.cancel()
            settings.asrEngine = oldEngine
            settings.pauseMediaWhileRecording = oldPause
            HUD.shared.hide(immediately: true)
        }
        controller.toggle()
        let began = ContinuousClock.now
        while controller.state != .recording, began.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        XCTAssertEqual(HUD.shared.model.compactStatusText, L("Microphone stopped · Press to insert captured speech"))
    }

    func testConnectionFailureKeepsCapturedSpeechForLocalRecovery() async throws {
        let settings = SettingsStore.shared
        let previousEngine = settings.asrEngine
        let previousPause = settings.pauseMediaWhileRecording
        settings.asrEngine = "soniox"
        settings.pauseMediaWhileRecording = false
        CompanionModel.shared.capturing = false
        let microphone = StartupMicrophone()
        let session = RejectedStartupSession()
        let controller = DictationController(requestMicrophone: { true }, recorder: microphone,
            makeLiveSession: { _ in session }, loadSonioxKey: { "synthetic-only" })
        defer {
            controller.cancel()
            settings.asrEngine = previousEngine
            settings.pauseMediaWhileRecording = previousPause
            HUD.shared.hide(immediately: true)
        }
        controller.toggle()
        let started = ContinuousClock.now
        while controller.state != .recording, started.duration(to: .now) < .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .recording)
        XCTAssertTrue(microphone.running)
        let url = try XCTUnwrap(microphone.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(HUD.shared.model.compactStatusText, L("Cloud unavailable · Recording continues locally"))
        controller.cancel()
        XCTAssertFalse(microphone.running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}

private final class StartupMicrophone: DictationMicrophone {
    var interruptDuringStart = false
    var running = false
    var url: URL?
    var level: Float { 0.1 }
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onInterrupted: ((Error?) -> Void)?
    func startInMemory() throws { running = true }
    func startToFile(url: URL) throws {
        self.url = url
        try Data([1, 2, 3]).write(to: url)
        running = true
        if interruptDuringStart { onInterrupted?(AudioCaptureError.microphoneUnavailable) }
    }
    func snapshot() -> [Float] { [] }
    func activitySnapshot(tailSeconds: Double) -> RecordingActivitySnapshot {
        .init(sampleCount: 16_000, sampleRate: 16_000, tail: [0.1], peakEnergy: 0.1)
    }
    func stop() -> [Float] { running = false; return [] }
}

private actor RejectedStartupSession: LiveTranscriptionSession {
    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws {
        throw SonioxTranscriberError.transport("Synthetic offline connection")
    }
    func append(_ samples: [Float]) async throws {}
    func finish() async throws -> String { "" }
    func detectedLanguage() async -> String? { nil }
    func cancel() async {}
}
