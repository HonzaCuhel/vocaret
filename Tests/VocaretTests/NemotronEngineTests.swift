import Darwin
import FluidAudio
import XCTest
@testable import VocaretCore

final class NemotronEngineTests: XCTestCase {
    func testLanguageSelectionUsesFixedLanguageOrAutomaticDetection() {
        XCTAssertEqual(NemotronEngine.language(selected: "auto", allowed: []), .auto)
        XCTAssertEqual(NemotronEngine.language(selected: "cs", allowed: ["en"]), .cs)
        XCTAssertEqual(NemotronEngine.language(selected: "auto", allowed: ["cs"]), .cs)
        XCTAssertEqual(NemotronEngine.language(selected: "auto", allowed: ["cs", "en"]), .auto)
        XCTAssertNil(NemotronEngine.language(selected: "vi", allowed: []))
        XCTAssertNil(NemotronEngine.language(selected: "auto", allowed: ["en", "vi"]))
    }

    func testMeetingCanDiscardAPreloadThatFinishesLate() async {
        let started = expectation(description: "loading cached stream")
        let gate = AsyncStream<Void>.makeStream()
        let engine = NemotronEngine { _, cachedOnly in
            XCTAssertTrue(cachedOnly)
            started.fulfill()
            for await _ in gate.stream {}
            return StreamingUnifiedAsrManager()
        }
        let preload = Task { await engine.prepareStreaming(language: .auto, cachedOnly: true) }
        await fulfillment(of: [started], timeout: 2)
        await engine.unloadStreamingIfIdle()
        gate.continuation.finish()
        let loaded = await preload.value
        let ready = await engine.streamingIsReady(language: .auto)
        XCTAssertFalse(loaded)
        XCTAssertFalse(ready)
    }

    func testDictationCanRepairFailedBackgroundLoad() async {
        let started = expectation(description: "checking cache")
        let repair = expectation(description: "one explicit repair")
        let gate = AsyncStream<Void>.makeStream()
        let engine = NemotronEngine { _, cachedOnly in
            if cachedOnly {
                started.fulfill()
                for await _ in gate.stream {}
                throw CocoaError(.fileReadCorruptFile)
            }
            repair.fulfill()
            return StreamingUnifiedAsrManager()
        }
        let preload = Task { await engine.prepareStreaming(language: .auto, cachedOnly: true) }
        await fulfillment(of: [started], timeout: 2)
        let dictation = Task { await engine.prepareStreaming(language: .auto) }
        gate.continuation.finish()
        let repaired = await dictation.value
        let loadedFromCache = await preload.value
        await fulfillment(of: [repair], timeout: 2)
        XCTAssertTrue(repaired)
        XCTAssertFalse(loadedFromCache)
    }

    func testSelectedStreamSurvivesIdleAndReleasesOnOptOutAndAfterMeetings() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOCARET_NEMOTRON_IDLE_WAV"] else {
            throw XCTSkip("Opt-in real Core ML residency test with a synthetic fixture")
        }
        let settings = SettingsStore.shared
        guard NemotronEngine.hasCachedStreamingModel(in: settings.modelsDir),
              NemotronEngine.hasCachedModel(in: settings.modelsDir) else {
            throw XCTSkip("Requires both local model caches")
        }
        let selection = settings.speechSelection
        let dictationLanguage = UserDefaults.standard.object(forKey: "dictationLanguage")
        let dictationLanguages = UserDefaults.standard.object(forKey: "dictationAutoLanguages")
        let previous = settings.keepModelLoaded
        let previousLanguage = settings.language
        let previousAllowed = settings.autoLanguages
        defer {
            settings.speechSelection = selection
            UserDefaults.standard.set(dictationLanguage, forKey: "dictationLanguage")
            UserDefaults.standard.set(dictationLanguages, forKey: "dictationAutoLanguages")
            settings.keepModelLoaded = previous
            settings.language = previousLanguage
            settings.autoLanguages = previousAllowed
        }
        settings.speechSelection = .localWithSonioxMeetings
        settings.dictationLanguage = "auto"
        settings.savedDictationAutoLanguages = []
        settings.keepModelLoaded = true
        settings.language = "auto"
        settings.autoLanguages = []
        let transcriber = Transcriber(nemotronIdleDelay: .seconds(3))
        let engine = NemotronEngine.shared
        await transcriber.unload()
        Self.reportFootprint("before")
        await transcriber.preloadForDictation()
        try await Task.sleep(for: .seconds(5))
        let ready = await engine.streamingIsReady(language: .auto)
        XCTAssertTrue(ready, "The first dictation after launch should use the preloaded stream")
        let batchReady = await engine.isReady(language: .auto)
        XCTAssertFalse(batchReady, "Dictation should not preload a second encoder")

        let reader = try MeetingAudioFileReader(url: URL(fileURLWithPath: path))
        var audio: [Float] = []
        while let block = try reader.next() { audio += block }
        let buffer = LiveAudioChunkBuffer(capacity: 600)
        XCTAssertTrue(buffer.yield(audio))
        buffer.finish()
        let cold = ContinuousClock.now
        let result = try await transcriber.streamLocalDictation(buffer, language: .auto) { _ in }
        let elapsed = cold.duration(to: .now)
        XCTAssertTrue(try XCTUnwrap(result).localizedCaseInsensitiveContains("zítra"))
        let warmed = await engine.streamingIsReady(language: .auto)
        XCTAssertTrue(warmed)
        print("[nemotron-idle] warm_dictation=\(elapsed)")
        Self.reportFootprint("after_dictation")
        try await Task.sleep(for: .seconds(5))
        let stillReady = await engine.streamingIsReady(language: .auto)
        XCTAssertTrue(stillReady, "An idle interval must not force the next local dictation to reload")
        Self.reportFootprint("after_dictation_idle")
        settings.keepModelLoaded = false
        await transcriber.applyModelResidencyPreference()
        try await Task.sleep(for: .milliseconds(250))
        let released = await engine.streamingIsReady(language: .auto)
        XCTAssertFalse(released)
        Self.reportFootprint("after_opt_out")
        settings.keepModelLoaded = true
        settings.speechSelection = .nemotron

        await transcriber.beginMeeting(engine: "nemotron")
        let parts = try await transcriber.transcribeMeetingChunk(samples: audio, offset: 0, engine: "nemotron")
        XCTAssertTrue(parts.map(\.text).joined(separator: " ").localizedCaseInsensitiveContains("zítra"))
        Self.reportFootprint("after_meeting_decode")
        try await Task.sleep(for: .seconds(5))
        let whileMeeting = await engine.isReady(language: .auto)
        XCTAssertTrue(whileMeeting, "Quiet meetings retain their active model")
        await transcriber.endMeeting()
        try await Task.sleep(for: .seconds(5))
        let afterMeeting = await engine.isReady(language: .auto)
        XCTAssertFalse(afterMeeting)
        Self.reportFootprint("after_meeting_idle")
    }

    private static func reportFootprint(_ phase: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            print("[nemotron-idle] phase=\(phase) footprint_bytes=\(info.phys_footprint) rss_bytes=\(info.resident_size)")
        }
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
