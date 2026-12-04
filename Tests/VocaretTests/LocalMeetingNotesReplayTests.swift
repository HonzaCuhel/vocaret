import XCTest
@testable import VocaretCore

final class LocalMeetingNotesReplayTests: XCTestCase {
    func testRealLocalNotesForLongTranscript() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let inputPath = environment["VOCARET_LOCAL_NOTES_REPLAY"] else {
            throw XCTSkip("Opt-in local Qwen meeting-notes replay from a Markdown transcript.")
        }

        let transcript = try String(contentsOfFile: inputPath, encoding: .utf8)
        XCTAssertFalse(transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        defer { LLMCleaner.shared.terminateOwnedServer() }

        let started = ContinuousClock.now
        let result = await MeetingNotesGenerator.shared.generate(markdownTranscript: transcript, provider: .local)
        let elapsed = started.duration(to: .now)
        await LLMCleaner.shared.finishMeetingNotes()
        print("[local-notes-replay] bytes=\(transcript.utf8.count) parts=\(result.completedParts)/\(result.totalParts) elapsed=\(elapsed)")
        if let outputPath = environment["VOCARET_LOCAL_NOTES_REPLAY_OUT"], let markdown = result.markdown {
            try markdown.write(toFile: outputPath, atomically: true, encoding: .utf8)
        }

        XCTAssertTrue(result.isComplete, result.failure?.localizedDescription ?? "Missing complete notes")
        XCTAssertEqual(result.completedParts, result.totalParts)
        let notes = try XCTUnwrap(result.markdown)
        XCTAssertTrue(notes.contains("## "), "The notes should retain a structured outline.")
    }

    func testExpiringOneWaiterDoesNotCancelSharedLocalStartup() async throws {
        guard ProcessInfo.processInfo.environment["VOCARET_LOCAL_NOTES_STARTUP_TEST"] == "1" else {
            throw XCTSkip("Opt-in shared local Qwen startup test; start with the local port free.")
        }
        defer { LLMCleaner.shared.terminateOwnedServer() }

        let transcript = "**Speaker 1 [00:00:20]:** We agreed to review the plan on Thursday."
        async let regular = MeetingNotesGenerator.shared.generate(markdownTranscript: transcript, provider: .local)
        let limited = MeetingNotesGenerator(limits: .init(requestTimeout: 0.1))
        let started = ContinuousClock.now
        let expired = await limited.generate(markdownTranscript: transcript, provider: .local)
        let elapsed = started.duration(to: .now)
        print("[local-notes-startup] timed-out request returned after \(elapsed)")
        XCTAssertEqual(expired.failure, .timedOut)
        XCTAssertLessThan(elapsed, .seconds(1))

        let result = await regular
        await LLMCleaner.shared.finishMeetingNotes()
        XCTAssertTrue(result.isComplete, result.failure?.localizedDescription ?? "Missing complete notes")
    }
}
