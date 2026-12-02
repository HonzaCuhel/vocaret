import XCTest
@testable import VocaretCore

/// One opt-in run: synthetic files only, hard cap of 120 audio seconds sent.
final class SonioxLatencyLiveTests: XCTestCase {
    func testSyntheticTwoTrackMeetingOnV6() async throws {
        guard ProcessInfo.processInfo.environment["VOCARET_LIVE_MEETING_TEST"] == "1" else {
            throw XCTSkip("Opt-in billable synthetic two-track meeting")
        }
        let key = try await AsyncAPIKeyAccess.shared.load(.soniox)
        let apiKey = try XCTUnwrap(key)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "com.jancuhel.vocaret"))
        let region = SonioxRegion(rawValue: SettingsStore(defaults: defaults).sonioxRegion) ?? .eu
        func read(_ name: String) throws -> [Float] {
            let reader = try MeetingAudioFileReader(url: URL(fileURLWithPath: "/tmp/vocaret-asr-fixtures/\(name).aiff"))
            var samples: [Float] = []
            while let block = try reader.next() { samples += block }
            return samples
        }
        let mine = try read("cs")
        let theirs = try read("en")
        let seconds = Double(mine.count + theirs.count) / 16_000 + 0.4
        XCTAssertLessThan(seconds + 42.33, 120, "Total authorized synthetic audio budget")
        let session = SonioxMeetingSession(configuration: .init(apiKey: apiKey, region: region,
            languageHints: ["en", "cs"], terms: [], enableSpeakerDiarization: true, languageHintsStrict: false),
            onUpdate: { _ in })
        defer { session.cancel() }
        for offset in stride(from: 0, to: max(mine.count, theirs.count), by: 3_200) {
            if offset < mine.count { session.append(Array(mine[offset..<min(offset + 3_200, mine.count)]), speaker: .me) }
            if offset < theirs.count { session.append(Array(theirs[offset..<min(offset + 3_200, theirs.count)]), speaker: .them) }
            try await Task.sleep(for: .milliseconds(200))
        }
        let stopped = ContinuousClock.now
        let result = await session.finish()
        print("[synthetic-meeting] audio_seconds=\(seconds) finish=\(stopped.duration(to: .now)) mine_segments=\(result.mine.count) call_segments=\(result.theirs.count) recovery=\(result.needsRecovery)")
        XCTAssertFalse(result.needsRecovery)
        XCTAssertTrue(result.mine.map(\.text).joined(separator: " ").localizedCaseInsensitiveContains("dokument"))
        XCTAssertTrue(result.theirs.map(\.text).joined(separator: " ").localizedCaseInsensitiveContains("report"))
    }

    func testSyntheticCzechEnglishAndMixedSpeechOnV5AndV6() async throws {
        guard ProcessInfo.processInfo.environment["VOCARET_LIVE_LATENCY_TEST"] == "1" else {
            throw XCTSkip("Opt-in billable synthetic speech comparison")
        }
        let key = try await AsyncAPIKeyAccess.shared.load(.soniox)
        let apiKey = try XCTUnwrap(key, "Soniox key missing")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "com.jancuhel.vocaret"))
        let region = SonioxRegion(rawValue: SettingsStore(defaults: defaults).sonioxRegion) ?? .eu
        func read(_ name: String) throws -> [Float] {
            let reader = try MeetingAudioFileReader(url: URL(fileURLWithPath: "/tmp/vocaret-asr-fixtures/\(name).aiff"))
            var audio: [Float] = []
            while let block = try reader.next() { audio += block }
            return audio
        }
        let czech = try read("cs")
        let english = try read("en")
        let fixtures: [(String, [Float], [String])] = [
            ("cs", czech, ["zítra", "schůzku", "dokument"]),
            ("en", english, ["check", "import", "report"]),
            ("mixed", czech + [Float](repeating: 0, count: 4_000) + english,
             ["zítra", "dokument", "check", "import", "report"])
        ]
        var sentSeconds = 8.0 // Conservative allowance for the first failed diagnostic stream.
        for model in ["stt-rt-v5", "stt-rt-v6"] {
            for (name, audio, anchors) in fixtures {
                sentSeconds += Double(audio.count) / 16_000 + 0.2
                guard sentSeconds <= 120 else { XCTFail("Authorized audio budget exceeded"); return }
                let transport = ComparisonSonioxTransport(model: model)
                let session = SonioxTranscriber(configuration: SonioxConfiguration(
                    apiKey: apiKey, region: region, languageHints: ["en", "cs"], terms: [], languageHintsStrict: false
                ), transport: transport)
                try await session.start { _ in }
                do {
                    for start in stride(from: 0, to: audio.count, by: 3_200) {
                        try await session.append(Array(audio[start..<min(start + 3_200, audio.count)]))
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    let stopped = ContinuousClock.now
                    let text = try await session.finish()
                    let elapsed = stopped.duration(to: .now)
                    let found = anchors.filter { text.localizedCaseInsensitiveContains($0) }
                    print("[synthetic-asr] model=\(model) fixture=\(name) sent_total_seconds=\(sentSeconds) finish=\(elapsed) anchors=\(found.count)/\(anchors.count) text=\(text)")
                    XCTAssertEqual(found.count, anchors.count, "Synthetic \(name) recognition failed on \(model)")
                } catch {
                    await session.cancel()
                    if model == "stt-rt-v5" {
                        print("[synthetic-asr] baseline-unavailable: \(error.localizedDescription)")
                        break
                    }
                    throw error
                }
            }
        }
    }
}

private actor ComparisonSonioxTransport: SonioxTransport {
    let model: String
    private let base = URLSessionSonioxTransport()
    init(model: String) { self.model = model }
    func connect(to url: URL, apiKey: String) async throws { try await base.connect(to: url, apiKey: apiKey) }
    func send(_ frame: SonioxOutboundFrame) async throws {
        if case .text(let text) = frame,
           var config = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           config["model"] != nil {
            config["model"] = model
            let data = try JSONSerialization.data(withJSONObject: config)
            try await base.send(.text(String(decoding: data, as: UTF8.self)))
        } else { try await base.send(frame) }
    }
    func receive() async throws -> Data { try await base.receive() }
    func close() async { await base.close() }
}
