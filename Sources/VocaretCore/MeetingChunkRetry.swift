enum MeetingChunkRetry {
    /// Retry an empty long-window decode at most twice. Split near a quiet
    /// point in the middle so the retries cover different, contiguous audio.
    static func ranges(in samples: [Float]) -> [Range<Int>] {
        let rate = MicRecorder.transcriptionSampleRate
        let seconds = Double(samples.count) / rate
        guard (4...13).contains(seconds) else { return [] }

        let energies = SpeechPause.frameEnergies(samples, sampleRate: rate)
        guard let threshold = SpeechPause.speechThreshold(energies) else { return [] }
        let middle = energies.count / 2
        let search = (energies.count * 2 / 5)...(energies.count * 3 / 5)
        guard let quietest = search.min(by: { first, second in
            if energies[first] == energies[second] {
                return abs(first - middle) < abs(second - middle)
            }
            return energies[first] < energies[second]
        }) else { return [] }

        let frameSamples = Int(SpeechPause.frameSeconds * rate)
        let split = quietest * frameSamples + frameSamples / 2
        // Exclude a half with fewer than 300 ms of above-threshold signal.
        // A brief click or speaker bleed alone should not trigger another decode.
        let minimumVoicedFrames = 6
        let left = energies[..<quietest].filter { $0 >= threshold }.count >= minimumVoicedFrames
        let right = energies[(quietest + 1)...].filter { $0 >= threshold }.count >= minimumVoicedFrames
        var ranges: [Range<Int>] = []
        if left { ranges.append(0..<split) }
        if right { ranges.append(split..<samples.count) }
        return ranges
    }
}
