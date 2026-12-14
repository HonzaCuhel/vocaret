import Foundation

enum SonioxRegion: String, CaseIterable, Sendable {
    case us
    case eu

    var webSocketURL: URL {
        switch self {
        case .us:
            URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
        case .eu:
            URL(string: "wss://stt-rt.eu.soniox.com/transcribe-websocket")!
        }
    }

    var restAPIBaseURL: URL {
        switch self {
        case .us:
            URL(string: "https://api.soniox.com")!
        case .eu:
            URL(string: "https://api.eu.soniox.com")!
        }
    }
}

struct SonioxConfiguration: Sendable {
    enum AudioFormat: String, Sendable {
        case float32 = "pcm_f32le"
        case signed16 = "pcm_s16le"

        var bytesPerSample: Int {
            switch self {
            case .float32: MemoryLayout<Float>.size
            case .signed16: MemoryLayout<Int16>.size
            }
        }

        func encode(_ samples: [Float]) -> Data {
            switch self {
            case .float32:
                let bits = samples.map { $0.bitPattern.littleEndian }
                return bits.withUnsafeBytes { Data($0) }
            case .signed16:
                let integers = samples.map { sample -> Int16 in
                    guard sample.isFinite else { return 0 }
                    let clipped = min(max(sample, -1), 1)
                    let scaled = Int((clipped * 32_768).rounded())
                    return Int16(clamping: scaled).littleEndian
                }
                return integers.withUnsafeBytes { Data($0) }
            }
        }
    }

    static let sampleRate = 16_000
    static let model = "stt-rt-v6"
    // Soniox's supported ISO codes; unsupported macOS preferences must not
    // turn an otherwise valid stream into a configuration error.
    static func preferredLanguageHints(_ identifiers: [String]) -> [String] {
        let supported = Set("af sq ar az eu be bn bs bg ca zh hr cs da nl en et fi fr gl de el gu he hi hu id it ja kn kk ko lv lt mk ms ml mr no fa pl pt pa ro ru sr sk sl es sw sv tl ta te th tr uk ur vi cy".split(separator: " ").map(String.init))
        var hints: [String] = []
        for identifier in identifiers {
            let code = identifier.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            guard supported.contains(code), !hints.contains(code) else { continue }
            hints.append(code)
        }
        return hints
    }

    static func dictationLanguageHints(
        selected: String, savedAutomatic: [String]?, preferred: [String] = Locale.preferredLanguages
    ) -> (codes: [String], strict: Bool) {
        if selected != "auto" { return ([selected], true) }
        if let savedAutomatic { return (savedAutomatic, !savedAutomatic.isEmpty) }

        let hints = preferredLanguageHints(preferred)
        // Soft hints can let similar-sounding languages through on Czech dictations.
        return (hints, hints.contains("cs"))
    }

    let apiKey: String
    let region: SonioxRegion
    let languageHints: [String]
    let terms: [String]
    let languageHintsStrict: Bool
    let enableSpeakerDiarization: Bool
    let audioFormat: AudioFormat

    init(
        apiKey: String,
        region: SonioxRegion,
        languageHints: [String],
        terms: [String],
        enableSpeakerDiarization: Bool = false,
        languageHintsStrict: Bool? = nil,
        audioFormat: AudioFormat = .float32
    ) {
        self.apiKey = apiKey
        self.region = region
        self.languageHints = languageHints
        self.terms = terms
        self.languageHintsStrict = languageHintsStrict ?? !languageHints.isEmpty
        self.enableSpeakerDiarization = enableSpeakerDiarization
        self.audioFormat = audioFormat
    }

    func data() throws -> Data {
        try JSONEncoder().encode(WireConfiguration(
            model: Self.model,
            audioFormat: audioFormat.rawValue,
            sampleRate: Self.sampleRate,
            numChannels: 1,
            languageHints: languageHints,
            languageHintsStrict: languageHintsStrict,
            enableLanguageIdentification: true,
            enableEndpointDetection: enableSpeakerDiarization ? nil : true,
            enableSpeakerDiarization: enableSpeakerDiarization,
            context: Context(terms: terms)
        ))
    }

    private struct WireConfiguration: Encodable {
        let model: String
        let audioFormat: String
        let sampleRate: Int
        let numChannels: Int
        let languageHints: [String]
        let languageHintsStrict: Bool
        let enableLanguageIdentification: Bool
        let enableEndpointDetection: Bool?
        let enableSpeakerDiarization: Bool
        let context: Context

        enum CodingKeys: String, CodingKey {
            case model
            case audioFormat = "audio_format"
            case sampleRate = "sample_rate"
            case numChannels = "num_channels"
            case languageHints = "language_hints"
            case languageHintsStrict = "language_hints_strict"
            case enableEndpointDetection = "enable_endpoint_detection"
            case enableLanguageIdentification = "enable_language_identification"
            case enableSpeakerDiarization = "enable_speaker_diarization"
            case context
        }
    }

    private struct Context: Encodable {
        let terms: [String]
    }
}

struct SonioxToken: Decodable, Equatable, Sendable {
    let text: String
    let isFinal: Bool
    let language: String?
    let speaker: String?
    let startMS: Double?
    let endMS: Double?

    enum CodingKeys: String, CodingKey {
        case text
        case isFinal = "is_final"
        case language
        case speaker
        case startMS = "start_ms"
        case endMS = "end_ms"
    }
}

struct SonioxResponse: Decodable, Equatable, Sendable {
    let tokens: [SonioxToken]
    let finished: Bool
    let errorCode: Int?
    let errorType: String?
    let errorMessage: String?
    let requestID: String?
    let processedAudioMS: Int?
    let finalAudioMS: Int?

    private enum CodingKeys: String, CodingKey {
        case tokens
        case finished
        case errorCode = "error_code"
        case errorType = "error_type"
        case errorMessage = "error_message"
        case requestID = "request_id"
        case processedAudioMS = "total_audio_proc_ms"
        case finalAudioMS = "final_audio_proc_ms"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tokens = try container.decodeIfPresent([SonioxToken].self, forKey: .tokens) ?? []
        finished = try container.decodeIfPresent(Bool.self, forKey: .finished) ?? false
        errorCode = try container.decodeIfPresent(Int.self, forKey: .errorCode)
        errorType = try container.decodeIfPresent(String.self, forKey: .errorType)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        requestID = try container.decodeIfPresent(String.self, forKey: .requestID)
        processedAudioMS = try container.decodeIfPresent(Int.self, forKey: .processedAudioMS)
        finalAudioMS = try container.decodeIfPresent(Int.self, forKey: .finalAudioMS)
    }
}

struct SonioxTranscriptUpdate: Equatable, Sendable {
    let visibleText: String
    let finalText: String
    let detectedLanguage: String?
    let didFinalize: Bool
}

struct SonioxTranscriptAccumulator: Sendable {
    private var committedText = ""
    private var tentativeText = ""
    private var finalLanguageWeights: [String: Int] = [:]

    var fullyCommittedText: String? {
        let text = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        return tentativeText.isEmpty && !text.isEmpty ? text : nil
    }

    var detectedLanguage: String? {
        finalLanguageWeights.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.first?.key
    }

    mutating func consume(_ data: Data) throws -> SonioxTranscriptUpdate {
        let response = try JSONDecoder().decode(SonioxResponse.self, from: data)
        return consume(response)
    }

    mutating func consume(_ response: SonioxResponse, renderText: Bool = true) -> SonioxTranscriptUpdate {
        var nextTentativeText = ""
        var didFinalize = false

        for token in response.tokens {
            switch token.text {
            case "<fin>":
                if token.isFinal { didFinalize = true }
            case "<end>":
                continue
            default:
                if token.isFinal {
                    committedText += token.text
                    if let language = token.language?.lowercased(), !language.isEmpty {
                        finalLanguageWeights[language, default: 0] += token.text.utf8.count
                    }
                } else {
                    nextTentativeText += token.text
                }
            }
        }

        tentativeText = nextTentativeText
        return SonioxTranscriptUpdate(
            visibleText: renderText ? committedText + tentativeText : "",
            finalText: renderText ? committedText.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            detectedLanguage: renderText ? detectedLanguage : nil,
            didFinalize: didFinalize
        )
    }
}
