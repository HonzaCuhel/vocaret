import FluidAudio
import Foundation
import XCTest
@testable import VocaretCore

final class NemotronAccuracyReplayTests: XCTestCase {
    func testReplaySeamKeepsOnlyOneCopyOfWordsAlreadyCommitted() {
        XCTAssertEqual(NemotronEngine.join("Zítra. Please", "please review the report.", mergingReplaySeam: true),
                       "Zítra. Please review the report.")
        XCTAssertEqual(NemotronEngine.join("Zítra. Please", "please review the report.", mergingReplaySeam: false),
                       "Zítra. Please please review the report.")
        XCTAssertEqual(NemotronEngine.join("Zítra. Please", "please please review the report.", mergingReplaySeam: true),
                       "Zítra. Please please review the report.")
        XCTAssertEqual(NemotronEngine.join("Připravíme snídani.", "Please review the report.", mergingReplaySeam: true),
                       "Připravíme snídani. Please review the report.")
    }

    func testOptInStreamingReplayComparesAutomaticAndFixedLanguagePrompts() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VOCARET_NEMOTRON_ACCURACY_FIXTURES"] else {
            throw XCTSkip("Generate synthetic audio with scripts/generate_nemotron_accuracy_fixtures.sh and set VOCARET_NEMOTRON_ACCURACY_FIXTURES")
        }
        guard NemotronEngine.hasCachedStreamingModel(in: SettingsStore.shared.modelsDir) else {
            throw XCTSkip("This probe must run without downloading a model")
        }
        let fixtures = URL(fileURLWithPath: directory, isDirectory: true)
        let engine = NemotronEngine.shared
        let prompts: [NemotronUnifiedLanguage] = [.auto, .cs, .en]
        for language in prompts {
            let loaded = await engine.prepareStreaming(language: language)
            guard loaded else { return XCTFail("Could not prepare cached streaming model for \(language.rawValue)") }

            for scenario in ["czech", "english", "accent", "mixed", "mixed-paused"] {
                let script = try String(contentsOf: fixtures.appendingPathComponent(scenario + ".txt"), encoding: .utf8)
                let reference = Self.words(in: script)
                guard !reference.isEmpty else { return XCTFail("Missing reference words for \(scenario)") }
                let audio = fixtures.appendingPathComponent(scenario + ".wav")
                let reader = try MeetingAudioFileReader(url: audio)
                var samples: [Float] = []
                while let block = try reader.next() {
                    guard samples.count + block.count <= 16_000 * 12 else {
                        return XCTFail("The probe accepts at most twelve seconds of synthetic speech")
                    }
                    samples += block
                }
                guard !samples.isEmpty else { return XCTFail("Empty audio for \(scenario)") }

                let buffer = LiveAudioChunkBuffer(capacity: 30)
                let timing = ReplayCaptionTiming()
                let start = ContinuousClock.now
                let recognition = Task {
                    try await engine.streamDictation(buffer, language: language) { _ in
                        await timing.record()
                    }
                }
                defer { recognition.cancel(); buffer.finish() }

                for offset in stride(from: 0, to: samples.count, by: LiveAudioChunkBuffer.packetSamples) {
                    let end = min(offset + LiveAudioChunkBuffer.packetSamples, samples.count)
                    try await Task.sleep(until: start.advanced(by: .seconds(Double(end) / 16_000)), clock: .continuous)
                    guard buffer.yield(Array(samples[offset..<end])) else {
                        return XCTFail("Streaming buffer overflow for \(scenario)/\(language.rawValue)")
                    }
                }
                let stopped = ContinuousClock.now
                buffer.finish()
                let text = try await recognition.value
                let finished = ContinuousClock.now
                let first = await timing.first.map { start.duration(to: $0) }
                let transcript = try XCTUnwrap(text)
                let edits = Self.wordEdits(reference: reference, hypothesis: Self.words(in: transcript))
                let errorRate = String(format: "%.1f", 100 * Double(edits) / Double(reference.count))
                let label = "scenario=\(scenario) prompt=\(language.rawValue)"
                let firstCaption = first.map { "\($0)" } ?? "none"
                print("[nemotron-accuracy] \(label) first=\(firstCaption) final=\(stopped.duration(to: finished)) words=\(reference.count) edits=\(edits) wer=\(errorRate)% text=\(transcript)")
                let matched = (language == .cs && scenario == "czech")
                    || (language == .en && ["english", "accent"].contains(scenario))
                if language == .auto, scenario == "mixed" {
                    XCTAssertTrue(transcript.localizedCaseInsensitiveContains("přineseme čerstvé pečivo"), label)
                    XCTAssertTrue(transcript.localizedCaseInsensitiveContains("review the latest report"), label)
                    XCTAssertTrue(transcript.localizedCaseInsensitiveContains("update the schedule"), label)
                }
                if language == .auto || matched {
                    XCTAssertNotNil(first, label)
                    XCTAssertFalse(transcript.isEmpty, label)
                }
            }
        }
    }

    private static func words(in text: String) -> [Substring] {
        text.lowercased().precomposedStringWithCanonicalMapping.split { !$0.isLetter && !$0.isNumber }
    }

    private static func wordEdits(reference: [Substring], hypothesis: [Substring]) -> Int {
        var previous = Array(0...hypothesis.count)
        for (referenceIndex, expected) in reference.enumerated() {
            var current = [referenceIndex + 1]
            for (hypothesisIndex, actual) in hypothesis.enumerated() {
                let deletion = previous[hypothesisIndex + 1] + 1
                let insertion = current[hypothesisIndex] + 1
                let substitution = previous[hypothesisIndex] + (expected == actual ? 0 : 1)
                current.append(min(deletion, insertion, substitution))
            }
            previous = current
        }
        return previous[hypothesis.count]
    }
}

private actor ReplayCaptionTiming {
    private(set) var first: ContinuousClock.Instant?
    func record() {
        if first == nil { first = .now }
    }
}
