import XCTest
@testable import VocaretCore

final class NemotronAccuracyReplayTests: XCTestCase {
    func testOptInAccentedEnglishAndBilingualStreamingReplay() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VOCARET_NEMOTRON_ACCURACY_FIXTURES"] else {
            throw XCTSkip("Opt-in synthetic fixtures and cached streaming model")
        }
        guard NemotronEngine.hasCachedStreamingModel(in: SettingsStore.shared.modelsDir) else {
            throw XCTSkip("This probe must run without downloading a model")
        }
        let engine = NemotronEngine.shared
        let loaded = await engine.prepareStreaming(language: .auto)
        guard loaded else { return XCTFail("Could not prepare the cached streaming model") }

        for scenario in ["accent", "mixed"] {
            let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(scenario + ".wav")
            let reader = try MeetingAudioFileReader(url: url)
            var samples: [Float] = []
            while let block = try reader.next() {
                guard samples.count + block.count <= 16_000 * 8 else {
                    return XCTFail("The probe accepts at most eight seconds of synthetic speech")
                }
                samples += block
            }
            let buffer = LiveAudioChunkBuffer(capacity: 30)
            let start = ContinuousClock.now
            let timing = ReplayCaptionTiming()
            let recognition = Task {
                try await engine.streamDictation(buffer, language: .auto) { _ in
                    await timing.record()
                }
            }
            defer { recognition.cancel(); buffer.finish() }
            for offset in stride(from: 0, to: samples.count, by: 1_600) {
                let end = min(offset + 1_600, samples.count)
                try await Task.sleep(until: start.advanced(by: .seconds(Double(end) / 16_000)), clock: .continuous)
                XCTAssertTrue(buffer.yield(Array(samples[offset..<end])))
            }
            let stopped = ContinuousClock.now
            buffer.finish()
            let result = try await recognition.value
            let final = stopped.duration(to: .now)
            let first = await timing.first.map { start.duration(to: $0) }
            let text = try XCTUnwrap(result)
            print("[nemotron-accuracy] scenario=\(scenario) first=\(first ?? .zero) final=\(final) text=\(text)")
            XCTAssertNotNil(first)
            XCTAssertFalse(text.isEmpty)
        }
    }
}

private actor ReplayCaptionTiming {
    private(set) var first: ContinuousClock.Instant?
    func record() { if first == nil { first = .now } }
}
