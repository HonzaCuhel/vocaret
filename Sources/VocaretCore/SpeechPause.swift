import Foundation

/// Decides, from the audio captured so far, whether the speaker has paused long
/// enough that it is worth transcribing early — and afterwards whether that
/// early transcript still covers everything they said.
///
/// Pure and cheap (one RMS pass), so it can run every few hundred milliseconds
/// while the hotkey is held. It measures silence directly rather than going
/// through `UtteranceChunker`, whose 0.25 s padding and 0.8 s merge gap are
/// meant for splitting long recordings and would hide exactly the pauses this
/// needs to see.
public enum SpeechPause {
    /// Trailing silence that counts as "finished a thought". Long enough not to
    /// fire between words, short enough that the decode is usually done by the
    /// time the key comes up.
    public static let endOfSpeechSilence = 0.5
    /// Below this there is not enough audio for an early decode to pay for itself.
    public static let minimumSpeculationSeconds = 1.0

    static let frameSeconds = 0.05
    /// Silence in a quiet room; below this nothing counts as speech however the
    /// rest of the clip is scaled. Matches `UtteranceChunker`.
    static let absoluteThreshold: Float = 0.0015
    /// A frame counts as speech at this fraction of the clip's loudest frame.
    static let relativeThreshold: Float = 0.06

    /// Root-mean-square energy per fixed-length frame.
    static func frameEnergies(_ samples: [Float], sampleRate: Double) -> [Float] {
        let frameLength = max(1, Int(frameSeconds * sampleRate))
        let frameCount = samples.count / frameLength
        guard frameCount > 0 else { return [] }
        var energies = [Float](repeating: 0, count: frameCount)
        for frame in 0..<frameCount {
            let start = frame * frameLength
            var sum: Float = 0
            for index in start..<(start + frameLength) { sum += samples[index] * samples[index] }
            energies[frame] = (sum / Float(frameLength)).squareRoot()
        }
        return energies
    }

    /// The energy above which a frame counts as speech, calibrated on the
    /// loudest frame so a quiet mic still works. Nil when the clip is silent.
    static func speechThreshold(_ energies: [Float]) -> Float? {
        guard let peak = energies.max(), peak > absoluteThreshold else { return nil }
        return max(absoluteThreshold, peak * relativeThreshold)
    }

    static func speechThreshold(peakEnergy: Float) -> Float? {
        guard peakEnergy > absoluteThreshold else { return nil }
        return max(absoluteThreshold, peakEnergy * relativeThreshold)
    }

    /// Seconds of silence at the end of `samples`, or nil when no speech has
    /// been detected at all yet.
    public static func trailingSilence(in samples: [Float], sampleRate: Double = MicRecorder.transcriptionSampleRate) -> Double? {
        let energies = frameEnergies(samples, sampleRate: sampleRate)
        guard let threshold = speechThreshold(energies),
              let lastSpeech = energies.lastIndex(where: { $0 > threshold }) else { return nil }
        let speechEnd = Double(lastSpeech + 1) * frameSeconds
        return max(0, Double(samples.count) / sampleRate - speechEnd)
    }

    /// True when it is worth starting a transcription of `samples` now.
    /// `alreadySpeculatedCount` is the sample count of the last early decode, so
    /// the same pause is not decoded twice.
    public static func shouldSpeculate(
        on samples: [Float],
        alreadySpeculatedCount: Int,
        sampleRate: Double = MicRecorder.transcriptionSampleRate
    ) -> Bool {
        guard Double(samples.count) / sampleRate >= minimumSpeculationSeconds else { return false }
        guard samples.count > alreadySpeculatedCount else { return false }
        if alreadySpeculatedCount > 0 {
            let energies = frameEnergies(samples, sampleRate: sampleRate)
            guard let threshold = speechThreshold(energies) else { return false }
            let frameLength = max(1, Int(frameSeconds * sampleRate))
            let firstNewFrame = min(
                energies.count,
                (alreadySpeculatedCount + frameLength - 1) / frameLength
            )
            guard firstNewFrame < energies.count,
                  energies[firstNewFrame...].contains(where: { $0 > threshold }) else { return false }
        }
        guard let silence = trailingSilence(in: samples, sampleRate: sampleRate) else { return false }
        return silence >= endOfSpeechSilence
    }

    /// Bounded equivalent used by the live recorder. Total duration and peak
    /// energy are streaming counters; only the recent tail is scanned.
    static func shouldSpeculate(
        on snapshot: RecordingActivitySnapshot,
        alreadySpeculatedCount: Int
    ) -> Bool {
        guard Double(snapshot.sampleCount) / snapshot.sampleRate >= minimumSpeculationSeconds else { return false }
        guard snapshot.sampleCount > alreadySpeculatedCount else { return false }
        guard let threshold = speechThreshold(peakEnergy: snapshot.peakEnergy) else { return false }

        if alreadySpeculatedCount > 0 {
            let newTailStart = max(0, alreadySpeculatedCount - snapshot.tailStartSample)
            guard newTailStart < snapshot.tail.count else { return false }
            let newEnergies = frameEnergies(
                Array(snapshot.tail[newTailStart...]),
                sampleRate: snapshot.sampleRate
            )
            guard newEnergies.contains(where: { $0 > threshold }) else { return false }
        }

        let energies = frameEnergies(snapshot.tail, sampleRate: snapshot.sampleRate)
        let trailingSilence: Double
        if let lastSpeech = energies.lastIndex(where: { $0 > threshold }) {
            let speechEnd = Double(lastSpeech + 1) * frameSeconds
            trailingSilence = max(0, Double(snapshot.tail.count) / snapshot.sampleRate - speechEnd)
        } else {
            trailingSilence = Double(snapshot.tail.count) / snapshot.sampleRate
        }
        return trailingSilence >= endOfSpeechSilence
    }

    /// Fast local recognition can refresh the caption while someone is
    /// speaking. Only start after a little more audio and new voiced frames.
    static func shouldPreview(on snapshot: RecordingActivitySnapshot, after previousCount: Int) -> Bool {
        let minimumNewSamples = Int(snapshot.sampleRate * 0.5)
        guard snapshot.sampleCount - previousCount >= minimumNewSamples,
              let threshold = speechThreshold(peakEnergy: snapshot.peakEnergy) else { return false }
        let start = max(0, previousCount - snapshot.tailStartSample)
        guard start < snapshot.tail.count else { return false }
        return frameEnergies(Array(snapshot.tail[start...]), sampleRate: snapshot.sampleRate)
            .contains { $0 > threshold }
    }

    /// True when a transcript covering the first `speculatedCount` samples still
    /// covers everything: the audio recorded after it must be silence, or the
    /// user said something the early decode never heard. The threshold is
    /// calibrated on the whole clip, so speech quieter than the rest still counts.
    public static func covers(
        _ speculatedCount: Int,
        of finalSamples: [Float],
        sampleRate: Double = MicRecorder.transcriptionSampleRate
    ) -> Bool {
        guard speculatedCount >= 0, finalSamples.count >= speculatedCount else { return false }
        if speculatedCount == finalSamples.count { return true }

        let frameLength = max(1, Int(frameSeconds * sampleRate))
        let energies = frameEnergies(finalSamples, sampleRate: sampleRate)
        // Key release can leave part of a frame. Only inspect samples in that
        // frame that arrived after the speculative transcript.
        let partialStart = max(speculatedCount, energies.count * frameLength)
        let partialTail = finalSamples[partialStart...]
        let partialEnergy = (partialTail.reduce(Float.zero) { $0 + $1 * $1 }
                             / Float(max(1, partialTail.count))).squareRoot()
        let peakEnergy = max(energies.max() ?? 0, partialEnergy)
        guard let threshold = speechThreshold(peakEnergy: peakEnergy) else { return true }
        let firstTailFrame = speculatedCount / frameLength
        return partialEnergy <= threshold && !energies[firstTailFrame...].contains { $0 > threshold }
    }
}
