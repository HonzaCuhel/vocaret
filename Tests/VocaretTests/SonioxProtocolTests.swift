import Foundation
import XCTest
@testable import VocaretCore

final class SonioxProtocolTests: XCTestCase {
    func testConfigurationUsesRealtimeV6Float16kAndVocabularyTerms() throws {
        let configuration = SonioxConfiguration(
            apiKey: "secret",
            region: .eu,
            languageHints: ["cs", "en"],
            terms: ["Slack", "pull request"]
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: configuration.data()) as? [String: Any]
        )
        XCTAssertNil(object["api_key"])
        XCTAssertEqual(object["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(object["audio_format"] as? String, "pcm_f32le")
        XCTAssertEqual(object["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(object["num_channels"] as? Int, 1)
        XCTAssertEqual(object["language_hints"] as? [String], ["cs", "en"])
        XCTAssertEqual(object["language_hints_strict"] as? Bool, true)
        XCTAssertEqual(object["enable_language_identification"] as? Bool, true)
        XCTAssertEqual(
            (object["context"] as? [String: Any])?["terms"] as? [String],
            ["Slack", "pull request"]
        )
        XCTAssertEqual(configuration.region.webSocketURL.absoluteString,
                       "wss://stt-rt.eu.soniox.com/transcribe-websocket")
    }

    func testSigned16BitAudioIsLittleEndianAndClipsOutOfRangeSamples() throws {
        let format = SonioxConfiguration.AudioFormat.signed16
        let data = format.encode([-2, -1, -0.5, 0, 0.5, 1, 2, .nan, .infinity])
        XCTAssertEqual(Array(data), [
            0x00, 0x80, 0x00, 0x80, 0x00, 0xC0, 0x00, 0x00, 0x00, 0x40,
            0xFF, 0x7F, 0xFF, 0x7F, 0x00, 0x00, 0x00, 0x00
        ])
        XCTAssertEqual(format.encode([Float](repeating: 0.1, count: 1_600)).count, 3_200)
    }

    func testUnrestrictedLanguageDetectionDoesNotEnableStrictHints() throws {
        let configuration = SonioxConfiguration(apiKey: "test", region: .eu, languageHints: [], terms: [])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: configuration.data()) as? [String: Any])
        XCTAssertEqual(object["language_hints_strict"] as? Bool, false)
    }

    func testForcedLanguageUsesStrictSingleLanguageHint() throws {
        let configuration = SonioxConfiguration(apiKey: "test", region: .eu, languageHints: ["cs"], terms: [])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: configuration.data()) as? [String: Any])
        XCTAssertEqual(object["language_hints"] as? [String], ["cs"])
        XCTAssertEqual(object["language_hints_strict"] as? Bool, true)
    }

    func testTentativeFinDoesNotCompleteADictation() throws {
        var subject = SonioxTranscriptAccumulator()
        let partial = try subject.consume(response(tokens: [("Ahoj", false), ("<fin>", false)]))
        XCTAssertFalse(partial.didFinalize)
        XCTAssertNil(subject.fullyCommittedText)
    }

    func testAccumulatorReplacesTentativeSuffixAndStopsAtFin() throws {
        var subject = SonioxTranscriptAccumulator()

        XCTAssertEqual(
            try subject.consume(response(tokens: [("Aho", false)])).visibleText,
            "Aho"
        )
        XCTAssertEqual(
            try subject.consume(response(tokens: [("Ahoj", false)])).visibleText,
            "Ahoj"
        )
        XCTAssertEqual(
            try subject.consume(response(tokens: [("Ahoj ", true)])).visibleText,
            "Ahoj "
        )

        let update = try subject.consume(response(tokens: [("<fin>", true)]))
        XCTAssertEqual(update.visibleText, "Ahoj ")
        XCTAssertEqual(update.finalText, "Ahoj")
        XCTAssertTrue(update.didFinalize)
    }

    func testAccumulatorKeepsFinalPrefixWhileReplacingOnlyNonFinalTokens() throws {
        var subject = SonioxTranscriptAccumulator()

        _ = try subject.consume(response(tokens: [("Hello ", true), ("wor", false)]))
        let revised = try subject.consume(response(tokens: [("world", false)]))
        XCTAssertEqual(revised.visibleText, "Hello world")

        let committed = try subject.consume(
            response(tokens: [("world", true), ("!", true), ("<end>", true)])
        )
        XCTAssertEqual(committed.visibleText, "Hello world!")
        XCTAssertFalse(committed.didFinalize)
    }

    func testAccumulatorAcceptsResponsesWithoutTokens() throws {
        var subject = SonioxTranscriptAccumulator()
        let update = try subject.consume(Data("{}".utf8))
        XCTAssertEqual(
            update,
            SonioxTranscriptUpdate(
                visibleText: "",
                finalText: "",
                detectedLanguage: nil,
                didFinalize: false
            )
        )
    }

    func testAccumulatorReportsDominantFinalTokenLanguage() throws {
        var subject = SonioxTranscriptAccumulator()
        let data = try JSONSerialization.data(withJSONObject: [
            "tokens": [
                ["text": "Ahoj ", "is_final": true, "language": "cs"],
                ["text": "ze ", "is_final": true, "language": "cs"],
                ["text": "Slacku", "is_final": true, "language": "en"],
                ["text": "<fin>", "is_final": true],
            ]
        ])

        let update = try subject.consume(data)

        XCTAssertEqual(update.finalText, "Ahoj ze Slacku")
        XCTAssertEqual(update.detectedLanguage, "cs")
        XCTAssertTrue(update.didFinalize)
    }

    private func response(tokens: [(String, Bool)]) throws -> Data {
        let object: [String: Any] = [
            "tokens": tokens.map { ["text": $0.0, "is_final": $0.1] }
        ]
        return try JSONSerialization.data(withJSONObject: object)
    }
}
