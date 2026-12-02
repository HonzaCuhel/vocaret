import Foundation

/// The input device controls callback sizes. Assemble fixed 100 ms packets so
/// queue capacity measures seconds of speech and WebSocket send frequency is
/// independent of the device. Overflow still sends the complete WAV to local
/// recognition rather than silently returning a truncated cloud transcript.
final class LiveAudioChunkBuffer: @unchecked Sendable {
    static let packetSamples = 1_600
    let stream: AsyncStream<[Float]>

    private let continuation: AsyncStream<[Float]>.Continuation
    private let lock = NSLock()
    private var pending: [Float] = []
    private var overflowed = false
    private var finished = false

    init(capacity: Int) {
        precondition(capacity > 0)
        let pair = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        stream = pair.stream
        continuation = pair.continuation
        pending.reserveCapacity(Self.packetSamples)
    }

    @discardableResult
    func yield(_ samples: [Float]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + Self.packetSamples - pending.count)
            pending.append(contentsOf: samples[offset..<end])
            offset = end
            if pending.count == Self.packetSamples, !enqueuePending() { return false }
        }
        return true
    }

    var hasOverflowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return overflowed
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        if !pending.isEmpty { _ = enqueuePending() }
        finished = true
        continuation.finish()
    }

    // Called under lock. Record overflow before a resumed consumer can check.
    private func enqueuePending() -> Bool {
        let result = continuation.yield(pending)
        pending = []
        switch result {
        case .enqueued: return true
        case .dropped: overflowed = true
        case .terminated: break
        @unknown default: break
        }
        finished = true
        continuation.finish()
        return false
    }
}
