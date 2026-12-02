import XCTest
@testable import VocaretCore

final class LiveAudioChunkBufferTests: XCTestCase {
    func testSmallCallbacksFitAndFlushExactTail() async {
        let subject = LiveAudioChunkBuffer(capacity: 3)
        // This audio used to overflow on callback count even though its total
        // size is less than three 100 ms packets.
        var accepted = true
        for index in 0..<25 { accepted = subject.yield(Array(repeating: Float(index), count: 160)) && accepted }
        XCTAssertTrue(accepted)
        subject.finish()
        var received: [[Float]] = []
        for await samples in subject.stream { received.append(samples) }
        XCTAssertEqual(received.map(\.count), [1600, 1600, 800])
        XCTAssertEqual(received.flatMap { $0 }, (0..<25).flatMap { Array(repeating: Float($0), count: 160) })
        XCTAssertFalse(subject.hasOverflowed)
    }

    func testOverflowFinishesStreamAndPreservesOldestAudio() async {
        let subject = LiveAudioChunkBuffer(capacity: 1)

        let firstPacket = Array(repeating: Float(1), count: LiveAudioChunkBuffer.packetSamples)
        let secondPacket = Array(repeating: Float(2), count: LiveAudioChunkBuffer.packetSamples)
        XCTAssertTrue(subject.yield(firstPacket))
        XCTAssertFalse(subject.yield(secondPacket))
        XCTAssertTrue(subject.hasOverflowed)

        var received: [[Float]] = []
        for await samples in subject.stream {
            received.append(samples)
        }
        XCTAssertEqual(received, [firstPacket])
    }

    func testExplicitFinishEndsWithoutReportingOverflow() async {
        let subject = LiveAudioChunkBuffer(capacity: 1)

        XCTAssertTrue(subject.yield([1]))
        subject.finish()

        var received: [[Float]] = []
        for await samples in subject.stream {
            received.append(samples)
        }
        XCTAssertEqual(received, [[1]])
        XCTAssertFalse(subject.hasOverflowed)
    }
}
