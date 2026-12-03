import Foundation

extension MeetingAudioFileReader {
    /// Benchmarks and short synthetic fixtures need all samples in memory.
    /// Long transcription uses the reader directly and processes bounded blocks.
    static func readSamples(from url: URL) throws -> [Float] {
        let reader = try MeetingAudioFileReader(url: url)
        var samples: [Float] = []
        while let block = try reader.next() {
            samples.append(contentsOf: block)
        }
        return samples
    }
}
