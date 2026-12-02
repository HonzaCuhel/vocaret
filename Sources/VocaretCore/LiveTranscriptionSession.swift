import Foundation
import Network

protocol LiveTranscriptionSession: AnyObject, Sendable {
    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws
    func append(_ samples: [Float]) async throws
    func finish() async throws -> String
    func detectedLanguage() async -> String?
    func processedAudioMilliseconds() async -> Int?
    func cancel() async
}

extension LiveTranscriptionSession {
    func processedAudioMilliseconds() async -> Int? { nil }
}

enum SonioxOutboundFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

protocol SonioxTransport: Sendable {
    func connect(to url: URL) async throws
    func send(_ frame: SonioxOutboundFrame) async throws
    func receive() async throws -> Data
    func close() async
}

enum SonioxTransportError: Error, LocalizedError {
    case notConnected
    case unexpectedMessage

    var errorDescription: String? {
        switch self {
        case .notConnected:
            "The Soniox connection is not open."
        case .unexpectedMessage:
            "Soniox returned an unsupported WebSocket message."
        }
    }
}

actor URLSessionSonioxTransport: SonioxTransport {
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?

    func connect(to url: URL) async throws {
        guard task == nil else { return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        let task = session.webSocketTask(with: url)
        self.session = session
        self.task = task
        task.resume()
    }

    func send(_ frame: SonioxOutboundFrame) async throws {
        guard let task else { throw SonioxTransportError.notConnected }
        switch frame {
        case .text(let text):
            try await task.send(.string(text))
        case .binary(let data):
            try await task.send(.data(data))
        }
    }

    func receive() async throws -> Data {
        guard let task else { throw SonioxTransportError.notConnected }
        switch try await task.receive() {
        case .string(let text):
            return Data(text.utf8)
        case .data(let data):
            return data
        @unknown default:
            throw SonioxTransportError.unexpectedMessage
        }
    }

    func close() async {
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }
}

/// Dictation uses the native WebSocket message transport so continuous audio
/// sends and incoming captions can make progress independently.
actor NetworkSonioxTransport: SonioxTransport {
    private var connection: NWConnection?

    func connect(to url: URL) async throws {
        guard connection == nil else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp)
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        let connection = NWConnection(to: .url(url), using: parameters)
        self.connection = connection
        connection.start(queue: .global(qos: .userInitiated))
    }

    func send(_ frame: SonioxOutboundFrame) async throws {
        guard let connection else { throw SonioxTransportError.notConnected }
        let data: Data
        let opcode: NWProtocolWebSocket.Opcode
        switch frame {
        case .text(let text): (data, opcode) = (Data(text.utf8), .text)
        case .binary(let bytes): (data, opcode) = (bytes, .binary)
        }
        let context = NWConnection.ContentContext(identifier: "Soniox",
            metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func receive() async throws -> Data {
        guard let connection else { throw SonioxTransportError.notConnected }
        while true {
            let (data, opcode): (Data?, NWProtocolWebSocket.Opcode?) = try await withCheckedThrowingContinuation { continuation in
                connection.receiveMessage { data, context, _, error in
                    if let error { continuation.resume(throwing: error); return }
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata
                    continuation.resume(returning: (data, metadata?.opcode))
                }
            }
            switch opcode {
            case .text, .binary: return data ?? Data()
            case .ping, .pong: continue
            default: throw SonioxTransportError.notConnected
            }
        }
    }

    func close() async {
        connection?.cancel()
        connection = nil
    }
}
