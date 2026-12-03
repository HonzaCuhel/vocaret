import XCTest
@testable import VocaretCore

final class SonioxRealtimeProbeTests: XCTestCase {
    func testSyntheticAudioFirstPartialAndFinalThroughLiveProvider() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOCARET_SONIOX_REALTIME_FIXTURE"] else {
            throw XCTSkip("Opt-in billable live Soniox check with synthetic WAV input and no vocabulary")
        }
        let reader = try MeetingAudioFileReader(url: URL(fileURLWithPath: path))
        var audio: [Float] = []
        while let block = try reader.next() { audio += block }
        guard !audio.isEmpty, audio.count <= 16_000 * 7 else {
            return XCTFail("The live probe accepts at most seven seconds of synthetic audio")
        }
        let loadedKey = try await AsyncAPIKeyAccess.shared.load(.soniox)
        let key = try XCTUnwrap(loadedKey, "Soniox key missing")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "com.jancuhel.vocaret"))
        let region = SonioxRegion(rawValue: SettingsStore(defaults: defaults).sonioxRegion) ?? .eu
        let session = SonioxTranscriber(configuration: .init(apiKey: key, region: region,
            languageHints: ["cs", "en"], terms: [], languageHintsStrict: false, audioFormat: .signed16),
            transport: NetworkSonioxTransport(), startTimeout: .seconds(5), audioSendTimeout: .seconds(2),
            endStreamOnFinish: true)
        let trace = CaptionTiming()
        let requested = ContinuousClock.now
        do {
            try await session.start { _ in await trace.received() }
            let began = ContinuousClock.now
            print("[soniox-probe] setup=\(requested.duration(to: began))")
            for start in stride(from: 0, to: audio.count, by: 1_600) {
                let end = min(audio.count, start + 1_600)
                try await Task.sleep(until: began.advanced(by: .seconds(Double(end) / 16_000)), clock: .continuous)
                try await session.append(Array(audio[start..<end]))
            }
            let stopped = ContinuousClock.now
            let countBeforeStop = await trace.count
            let text = try await session.finish()
            let first = await trace.first
            let count = await trace.count
            let missing = ["dnes", "korun", "zítra"].filter { !text.localizedCaseInsensitiveContains($0) }
            print("[soniox-probe] first_partial=\(first.map { began.duration(to: $0) } ?? .zero) updates=\(count) finalization=\(stopped.duration(to: .now)) missing_words=\(missing.count)")
            let receivedEnd = await session.receivedEndOfStream
            let fullyConfirmed = await session.confirmedTranscript() != nil
            print("[soniox-probe] end_ack=\(receivedEnd) fully_confirmed=\(fullyConfirmed)")
            XCTAssertLessThan(try XCTUnwrap(first), stopped)
            XCTAssertGreaterThan(countBeforeStop, 1)
            XCTAssertTrue(receivedEnd)
            XCTAssertEqual(missing.count, 0)
        } catch {
            await session.cancel()
            let count = await trace.count
            if case SonioxTranscriberError.transport("Timed out sending audio to Soniox.") = error {
                XCTFail("Soniox send timed out after \(requested.duration(to: .now)); partial updates=\(count)")
            } else if case SonioxTranscriberError.server(let code, _, _, _) = error {
                XCTFail("Soniox returned status \(code); partial updates=\(count)")
            } else if case SonioxTranscriberError.finalizationTimedOut = error {
                let first = await trace.first
                let processed = await session.processedAudioMilliseconds() ?? -1
                XCTFail("Soniox finalization timed out; partial updates=\(count) first_from_request=\(first.map { requested.duration(to: $0) } ?? .zero) processed_ms=\(processed)")
            } else {
                XCTFail("Soniox request failed after \(requested.duration(to: .now)); partial updates=\(count)")
            }
        }
    }
}

private actor CaptionTiming {
    private(set) var first: ContinuousClock.Instant?
    private(set) var count = 0
    func received() {
        if first == nil { first = .now }
        count += 1
    }
}
