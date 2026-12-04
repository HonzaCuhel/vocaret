import XCTest
@testable import VocaretCore

final class MeetingChunkRetryTests: XCTestCase {
    func testSplitAtQuietFrameCoversTheWindowWithoutOverlap() {
        let samples = audio(5.70, level: 0.06) + audio(0.05, level: 0.002) + audio(3.80, level: 0.06)
        let split = 91_600
        XCTAssertEqual(MeetingChunkRetry.ranges(in: samples), [0..<split, split..<samples.count])
    }

    func testSilentAndVeryShortWindowsDoNotRetry() {
        XCTAssertTrue(MeetingChunkRetry.ranges(in: audio(10, level: 0)).isEmpty)
        XCTAssertTrue(MeetingChunkRetry.ranges(in: audio(10, level: 0.001)).isEmpty)
        XCTAssertTrue(MeetingChunkRetry.ranges(in: audio(3, level: 0.1)).isEmpty)
    }

    func testOnlyHalfWithSustainedSignalIsRetried() {
        let samples = audio(4, level: 0) + audio(0.05, level: 0.1) +
            audio(1, level: 0) + audio(4.95, level: 0.1)
        let ranges = MeetingChunkRetry.ranges(in: samples)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?.upperBound, samples.count)
        XCTAssertGreaterThan(ranges.first?.lowerBound ?? 0, samples.count / 4)
    }

    private func audio(_ seconds: Double, level: Float) -> [Float] {
        let count = Int((seconds * MicRecorder.transcriptionSampleRate).rounded())
        return [Float](repeating: level, count: count)
    }
}
