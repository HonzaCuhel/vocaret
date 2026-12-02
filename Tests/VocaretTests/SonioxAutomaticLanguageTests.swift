import XCTest
@testable import VocaretCore

final class SonioxAutomaticLanguageTests: XCTestCase {
    func testNewModelAndEndpointingAreEncoded() throws {
        let data = try SonioxConfiguration(apiKey: "synthetic", region: .eu, languageHints: [], terms: []).data()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(json["enable_endpoint_detection"] as? Bool, true)
    }

    func testSystemLanguageHintsAreCanonicalAndRemainSoft() throws {
        let hints = SonioxConfiguration.preferredLanguageHints(["en-CZ", "cs-CZ", "en-US", "xx-XX", "zh-Hant"])
        XCTAssertEqual(hints, ["en", "cs", "zh"])
        let config = SonioxConfiguration(apiKey: "synthetic", region: .eu, languageHints: hints,
            terms: [], languageHintsStrict: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: config.data()) as? [String: Any])
        XCTAssertEqual(json["language_hints_strict"] as? Bool, false)
    }

    func testExplicitLanguageRestrictionIsPreserved() throws {
        let config = SonioxConfiguration(apiKey: "synthetic", region: .eu, languageHints: ["de"], terms: [])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: config.data()) as? [String: Any])
        XCTAssertEqual(json["language_hints_strict"] as? Bool, true)
    }
}
