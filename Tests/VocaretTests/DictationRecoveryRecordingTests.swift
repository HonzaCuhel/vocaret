import XCTest
@testable import VocaretCore

final class DictationRecoveryRecordingTests: XCTestCase {
    func testTemporaryAudioIsPrivateUniqueAndDeletedAtEnd() throws {
        let first = try DictationRecoveryRecording()
        let second = try DictationRecoveryRecording()
        defer { first.remove(); second.remove() }
        XCTAssertNotEqual(first.url, second.url)
        let directory = first.url.deletingLastPathComponent()
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        try Data([1, 2, 3]).write(to: first.url)
        first.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.deletingLastPathComponent().path))
        first.remove()
    }
}
