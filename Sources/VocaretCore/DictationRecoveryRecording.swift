import Foundation

/// Cloud dictation keeps a recovery WAV on private temporary storage instead
/// of retaining a second, ever-growing copy of microphone audio in RAM.
final class DictationRecoveryRecording: Sendable {
    let url: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocaret-dictation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent("audio.wav")
    }

    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    deinit { remove() }
}
