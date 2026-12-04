import XCTest
@testable import VocaretCore

final class SonioxAutomaticLanguageTests: XCTestCase {
    func testNewModelAndEndpointingAreEncoded() throws {
        let data = try SonioxConfiguration(apiKey: "synthetic", region: .eu, languageHints: [], terms: []).data()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(json["enable_endpoint_detection"] as? Bool, true)
    }

    func testCzechMacRestrictsDefaultDictationToPreferredLanguages() throws {
        try assertDictationLanguages(
            selected: "auto", savedAutomatic: nil, preferred: ["en-CZ", "cs_CZ", "en-US", "xx-XX"],
            expected: ["en", "cs"], strict: true
        )
    }

    func testExplicitAllLanguagesOverridesCzechMacDefault() throws {
        try assertDictationLanguages(
            selected: "auto", savedAutomatic: [], preferred: ["en-CZ", "cs-CZ"],
            expected: [], strict: false
        )
    }

    func testCzechSystemPreferencesKeepOtherPreferredLanguages() throws {
        try assertDictationLanguages(
            selected: "auto", savedAutomatic: nil, preferred: ["cs-CZ", "pl-PL", "de-DE"],
            expected: ["cs", "pl", "de"], strict: true
        )
    }

    func testSystemHintsStaySoftWithoutCzech() throws {
        try assertDictationLanguages(
            selected: "auto", savedAutomatic: nil, preferred: ["en-CZ", "de-DE", "zh-Hant", "xx-XX"],
            expected: ["en", "de", "zh"], strict: false
        )
    }

    func testExplicitDetectionLanguagesReplaceSystemDefaults() throws {
        try assertDictationLanguages(
            selected: "auto", savedAutomatic: ["cs", "de"], preferred: ["en-CZ", "cs-CZ"],
            expected: ["cs", "de"], strict: true
        )
    }

    func testExplicitLanguageRestrictionIsPreserved() throws {
        try assertDictationLanguages(
            selected: "de", savedAutomatic: ["cs", "en"], preferred: ["en-CZ", "cs-CZ"],
            expected: ["de"], strict: true
        )
    }

    private func assertDictationLanguages(
        selected: String, savedAutomatic: [String]?, preferred: [String],
        expected: [String], strict: Bool, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let hints = SonioxConfiguration.dictationLanguageHints(
            selected: selected, savedAutomatic: savedAutomatic, preferred: preferred
        )
        let config = SonioxConfiguration(apiKey: "synthetic", region: .eu, languageHints: hints.codes,
            terms: [], languageHintsStrict: hints.strict)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: config.data()) as? [String: Any])
        XCTAssertEqual(json["language_hints"] as? [String], expected, file: file, line: line)
        XCTAssertEqual(json["language_hints_strict"] as? Bool, strict, file: file, line: line)
    }
}
