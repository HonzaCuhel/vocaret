import XCTest
@testable import VocaretCore

final class NemotronEngineTests: XCTestCase {
    func testLanguageSelectionPreservesExplicitRestrictions() {
        XCTAssertEqual(NemotronEngine.language(selected: "auto", allowed: []), .auto)
        XCTAssertEqual(NemotronEngine.language(selected: "cs", allowed: ["en"]), .cs)
        XCTAssertEqual(NemotronEngine.language(selected: "auto", allowed: ["cs"]), .cs)
        XCTAssertNil(NemotronEngine.language(selected: "auto", allowed: ["cs", "en"]))
        XCTAssertNil(NemotronEngine.language(selected: "vi", allowed: []))
    }

    func testCachedNemotronTranscribesBothLanguagesThroughDictationPath() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOCARET_NEMOTRON_MIXED_WAV"] else {
            throw XCTSkip("Opt-in synthetic Czech/English fixture with the cached Nemotron model")
        }
        let settings = SettingsStore.shared
        let engine = settings.asrEngine
        let language = settings.language
        let allowed = settings.autoLanguages
        defer {
            settings.asrEngine = engine
            settings.language = language
            settings.autoLanguages = allowed
        }
        settings.asrEngine = "nemotron"
        settings.language = "auto"
        settings.autoLanguages = []
        let reader = try MeetingAudioFileReader(url: URL(fileURLWithPath: path))
        var audio: [Float] = []
        while let block = try reader.next() { audio += block }
        await Transcriber.shared.preload()
        let ready = await Transcriber.shared.isReady
        XCTAssertTrue(ready)
        let start = ContinuousClock.now
        let text = try await Transcriber.shared.transcribe(samples: audio)
        print("[nemotron-dictation] warm_decode=\(start.duration(to: .now))")
        XCTAssertTrue(text.localizedCaseInsensitiveContains("pošli mi to"))
        XCTAssertTrue(text.localizedCaseInsensitiveContains("report tomorrow morning"))
        XCTAssertTrue(text.localizedCaseInsensitiveContains("vůbec nereaguje"))
        await Transcriber.shared.unload()
    }
}
