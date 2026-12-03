import XCTest
@testable import VocaretCore

final class TranscriberLanguagePolicyTests: XCTestCase {
    func testFormerDefaultAndCloudRecoveryUseCompatibleLocalNemotron() {
        XCTAssertEqual(Transcriber.decoder(for: "nemotron", selected: "auto", allowed: []), .nemotron(.auto))
        XCTAssertEqual(Transcriber.decoder(for: Transcriber.localRecoveryEngine, selected: "de", allowed: []), .nemotron(.de))
    }

    func testParakeetHonorsSingleHintAndDetectsMultipleLanguagesAutomatically() {
        XCTAssertEqual(Transcriber.decoder(for: "parakeet", selected: "de", allowed: []), .parakeet("de"))
        XCTAssertEqual(Transcriber.decoder(for: "parakeet", selected: "auto", allowed: ["de"]), .parakeet("de"))
        XCTAssertEqual(Transcriber.decoder(for: "parakeet", selected: "auto", allowed: ["cs", "en"]), .parakeet(nil))
    }

    func testMissingLanguageSupportNeverSilentlySwitchesToCloud() {
        XCTAssertNil(Transcriber.decoder(for: "nemotron", selected: "vi", allowed: []))
        XCTAssertNil(Transcriber.decoder(for: "parakeet", selected: "vi", allowed: []))
        XCTAssertNil(Transcriber.decoder(for: Transcriber.localRecoveryEngine, selected: "auto", allowed: ["en", "vi"]))
    }
}
