import Foundation

enum SonioxTranscriberError: Error, Equatable, LocalizedError, Sendable {
    case invalidState
    case invalidResponse
    case server(code: Int, type: String, message: String, requestID: String?)
    case transport(String)
    case finalizationTimedOut
    case prematureClosure
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidState:
            return "The live transcription session is not running."
        case .invalidResponse:
            return "Soniox returned a response that Vocaret could not read."
        case .server(let code, let type, let message, _):
            return "Soniox error \(code) \(type): \(message)"
        case .transport(let message):
            return "Soniox connection failed: \(message)"
        case .finalizationTimedOut:
            return "Soniox did not finish the transcript in time."
        case .prematureClosure:
            return "Soniox ended the stream before transcription completed."
        case .cancelled:
            return "Live transcription was cancelled."
        }
    }
}

typealias SonioxSleep = @Sendable (Duration) async throws -> Void

private actor OrderedSonioxWriter {
    private let transport: any SonioxTransport
    private var tail: Task<Void, Error>?

    init(transport: any SonioxTransport) {
        self.transport = transport
    }

    func send(_ frame: SonioxOutboundFrame) async throws {
        let previous = tail
        let next = Task { [transport] in
            if let previous { try await previous.value }
            try Task.checkCancellation()
            try await transport.send(frame)
        }
        tail = next
        try await next.value
    }

    func cancel() {
        tail?.cancel()
        tail = nil
    }
}

actor SonioxTranscriber: LiveTranscriptionSession {
    private enum State {
        case idle
        case starting
        case running
        case finishing
        case terminal
    }

    private let configuration: SonioxConfiguration
    private let transport: any SonioxTransport
    private let writer: OrderedSonioxWriter
    private let startTimeout: Duration
    private let audioSendTimeout: Duration
    private let endStreamOnFinish: Bool
    private let finalizationTimeout: Duration
    private let diarizationPublishInterval: Duration
    private let sleep: SonioxSleep

    private var state: State = .idle
    private var accumulator = SonioxTranscriptAccumulator()
    private var diarization = SonioxDiarizationAccumulator()
    private var onPartial: (@Sendable (String) async -> Void)?
    private var onDiarizedSegments: (@Sendable ([SonioxDiarizedSegment]) async -> Void)?
    private var lastPublishedPartial = ""
    private var processedAudioMS: Int?
    private var sentSamples = 0
    private var finalAudioMS = 0
    private var requestedFinalization = false
    private(set) var receivedEndOfStream = false
    private var lastPublishedDiarization: [SonioxDiarizedSegment] = []
    private var receiveTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var diarizationPublishTask: Task<Void, Never>?
    private var diarizationRevision = 0
    private var finishContinuation: CheckedContinuation<String, Error>?
    private var terminalResult: Result<String, SonioxTranscriberError>?
    private var closingTask: Task<Void, Never>?

    init(
        configuration: SonioxConfiguration,
        transport: any SonioxTransport = URLSessionSonioxTransport(),
        startTimeout: Duration = .seconds(15),
        audioSendTimeout: Duration = .seconds(10),
        endStreamOnFinish: Bool = false,
        finalizationTimeout: Duration = .seconds(5),
        diarizationPublishInterval: Duration = .zero,
        sleep: @escaping SonioxSleep = { duration in
            try await ContinuousClock().sleep(for: duration)
        }
    ) {
        self.configuration = configuration
        self.transport = transport
        writer = OrderedSonioxWriter(transport: transport)
        self.startTimeout = startTimeout
        self.audioSendTimeout = audioSendTimeout
        self.endStreamOnFinish = endStreamOnFinish
        self.finalizationTimeout = finalizationTimeout
        self.diarizationPublishInterval = diarizationPublishInterval
        self.sleep = sleep
    }

    func start(onPartial: @escaping @Sendable (String) async -> Void) async throws {
        try await start(onPartial: onPartial, onDiarizedSegments: nil)
    }

    func start(
        onPartial: @escaping @Sendable (String) async -> Void,
        onDiarizedSegments: (@Sendable ([SonioxDiarizedSegment]) async -> Void)?
    ) async throws {
        try await withTaskCancellationHandler {
            try await startWhileActive(onPartial: onPartial, onDiarizedSegments: onDiarizedSegments)
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    private func startWhileActive(
        onPartial: @escaping @Sendable (String) async -> Void,
        onDiarizedSegments: (@Sendable ([SonioxDiarizedSegment]) async -> Void)?
    ) async throws {
        guard state == .idle else { throw SonioxTranscriberError.invalidState }
        state = .starting

        // A WebSocket handshake/configuration send must not keep a meeting in
        // "Starting" forever. Closing the transport unblocks its pending send.
        timeoutTask = Task { [weak self, startTimeout] in
            do { try await ContinuousClock().sleep(for: startTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.startDidTimeOut()
        }
        defer {
            timeoutTask?.cancel()
            timeoutTask = nil
        }

        do {
            try Task.checkCancellation()
            let configurationData = try configuration.data()
            guard let configurationText = String(data: configurationData, encoding: .utf8) else {
                throw SonioxTranscriberError.invalidResponse
            }
            try await transport.connect(to: configuration.region.webSocketURL, apiKey: configuration.apiKey)
            try validateStartingState()
            try await writer.send(.text(configurationText))
            try validateStartingState()
        } catch {
            if case .failure(let terminalError) = terminalResult { throw terminalError }
            let mapped = error as? SonioxTranscriberError ?? (
                Task.isCancelled || error is CancellationError
                    ? .cancelled : .transport(error.localizedDescription)
            )
            await complete(.failure(mapped))
            throw mapped
        }

        self.onPartial = onPartial
        self.onDiarizedSegments = onDiarizedSegments
        state = .running
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    private func validateStartingState() throws {
        if case .failure(let error) = terminalResult { throw error }
        try Task.checkCancellation()
        guard state == .starting else { throw SonioxTranscriberError.invalidState }
    }

    func append(_ samples: [Float]) async throws {
        if case .failure(let error) = terminalResult { throw error }
        guard state == .running else { throw SonioxTranscriberError.invalidState }
        guard !samples.isEmpty else { return }

        // A stalled send otherwise prevents the feed from draining on release,
        // before finish() can even start its own deadline. Close the transport
        // to unblock the send and let retained microphone audio recover locally.
        let deadline = Task { [weak self, sleep, audioSendTimeout] in
            do { try await sleep(audioSendTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.audioSendDidTimeOut()
        }
        defer { deadline.cancel() }

        do {
            try await writer.send(.binary(configuration.audioFormat.encode(samples)))
            sentSamples += samples.count
        } catch {
            if case .failure(let terminalError) = terminalResult { throw terminalError }
            let mapped = SonioxTranscriberError.transport(error.localizedDescription)
            await complete(.failure(mapped))
            throw mapped
        }
    }

    func finish() async throws -> String {
        try await withTaskCancellationHandler {
            try await finishWhileActive()
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func processedAudioMilliseconds() async -> Int? { processedAudioMS }

    func confirmedTranscript() async -> String? { coveredTranscript }

    /// Soniox separately reports how much audio it has committed. An absent
    /// terminal frame must never make us paste a partial or truncate the tail.
    private var coveredTranscript: String? {
        guard requestedFinalization, sentSamples > 0 else { return nil }
        // Round up: a fractional millisecond of outgoing audio is still audio.
        let samplesPerMillisecond = SonioxConfiguration.sampleRate / 1_000
        let requiredMilliseconds = (sentSamples - 1) / samplesPerMillisecond + 1
        guard finalAudioMS >= requiredMilliseconds else { return nil }
        return accumulator.fullyCommittedText
    }

    func detectedLanguage() -> String? {
        accumulator.detectedLanguage
    }

    func diarizedSegments() -> [SonioxDiarizedSegment] {
        diarization.visibleSegments
    }

    func finalizedDiarizedSegments() -> [SonioxDiarizedSegment] {
        diarization.finalizedSegments
    }

    func recoveryStart() -> Double? {
        guard finalAudioMS > 0, sentSamples > 0 else { return nil }
        return min(Double(finalAudioMS) / 1_000, Double(sentSamples) / Double(SonioxConfiguration.sampleRate))
    }

    private func finishWhileActive() async throws -> String {
        guard state == .running else {
            if let terminalResult {
                await closingTask?.value
                return try terminalResult.get()
            }
            throw SonioxTranscriberError.invalidState
        }
        state = .finishing

        if Task.isCancelled {
            await complete(.failure(.cancelled))
            throw SonioxTranscriberError.cancelled
        }

        // Include final silence and the finalize request in the deadline,
        // not just the response after both sends have already completed.
        timeoutTask = Task { [weak self, finalizationTimeout, sleep] in
            do { try await sleep(finalizationTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.finalizationDidTimeOut()
        }

        do {
            requestedFinalization = true
            if endStreamOnFinish {
                try await writer.send(.text(""))
            } else {
                let silenceBytes = SonioxConfiguration.sampleRate / 5 * configuration.audioFormat.bytesPerSample
                try await writer.send(.binary(Data(count: silenceBytes)))
                try await writer.send(.text(#"{"type":"finalize"}"#))
            }
        } catch {
            if let terminalResult {
                await closingTask?.value
                return try terminalResult.get()
            }
            let mapped: SonioxTranscriberError = Task.isCancelled || error is CancellationError
                ? .cancelled
                : .transport(error.localizedDescription)
            await complete(.failure(mapped))
            throw mapped
        }

        if let terminalResult {
            await closingTask?.value
            return try terminalResult.get()
        }

        return try await withCheckedThrowingContinuation { continuation in
            finishContinuation = continuation
        }
    }

    func cancel() async {
        await complete(.failure(.cancelled))
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            let data: Data
            do {
                data = try await transport.receive()
            } catch {
                if terminalResult != nil || Task.isCancelled { return }
                await complete(.failure(.transport(error.localizedDescription)))
                return
            }

            let response: SonioxResponse
            do {
                response = try JSONDecoder().decode(SonioxResponse.self, from: data)
            } catch {
                await complete(.failure(.invalidResponse))
                return
            }

            if let errorCode = response.errorCode {
                await complete(.failure(.server(
                    code: errorCode,
                    type: response.errorType ?? "unknown",
                    message: response.errorMessage ?? "Unknown server error.",
                    requestID: response.requestID
                )))
                return
            }

            processedAudioMS = response.processedAudioMS ?? processedAudioMS
            if let final = response.finalAudioMS { finalAudioMS = max(final, finalAudioMS) }
            if response.finished { receivedEndOfStream = true }
            let update = accumulator.consume(response, renderText: diarizationPublishInterval == .zero || state == .finishing)
            // Acknowledgments only complete a stream after our own stop.
            // Capture this before callbacks, which can reenter the actor.
            let acknowledged = endStreamOnFinish ? response.finished : update.didFinalize && requestedFinalization
            let shouldComplete = acknowledged && state == .finishing
            if configuration.enableSpeakerDiarization {
                diarization.consume(response)
                diarizationRevision &+= 1
                if diarizationPublishInterval == .zero {
                    await publishDiarization()
                } else if !shouldComplete {
                    scheduleDiarizationPublish()
                }
            }
            if !update.visibleText.isEmpty,
               update.visibleText != lastPublishedPartial,
               !shouldComplete {
                lastPublishedPartial = update.visibleText
                await onPartial?(update.visibleText)
            }
            if shouldComplete {
                await complete(.success(update.finalText))
                return
            }
            if response.finished {
                await complete(.failure(.prematureClosure))
                return
            }
        }
    }

    private func scheduleDiarizationPublish() {
        guard diarizationPublishTask == nil, onDiarizedSegments != nil else { return }
        diarizationPublishTask = Task { [weak self, diarizationPublishInterval] in
            do { try await Task.sleep(for: diarizationPublishInterval) } catch { return }
            await self?.publishDiarization()
        }
    }

    private func publishDiarization() async {
        let revision = diarizationRevision
        defer {
            diarizationPublishTask = nil
            if revision != diarizationRevision { scheduleDiarizationPublish() }
        }
        guard !Task.isCancelled, let onDiarizedSegments else { return }
        let segments = diarization.visibleSegments
        guard segments != lastPublishedDiarization else { return }
        lastPublishedDiarization = segments
        await onDiarizedSegments(segments)
    }

    private func finalizationDidTimeOut() async {
        guard state == .finishing, terminalResult == nil else { return }
        if let coveredTranscript { await complete(.success(coveredTranscript)) }
        else { await complete(.failure(.finalizationTimedOut)) }
    }

    private func startDidTimeOut() async {
        guard state == .starting, terminalResult == nil else { return }
        await complete(.failure(.transport("Timed out connecting to Soniox.")))
    }

    private func audioSendDidTimeOut() async {
        guard state == .running, terminalResult == nil else { return }
        await complete(.failure(.transport("Timed out sending audio to Soniox.")))
    }

    private func complete(_ result: Result<String, SonioxTranscriberError>) async {
        guard terminalResult == nil else {
            await closingTask?.value
            return
        }
        terminalResult = result
        state = .terminal
        timeoutTask?.cancel()
        timeoutTask = nil
        diarizationPublishTask?.cancel()
        diarizationPublishTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        onPartial = nil
        onDiarizedSegments = nil
        let closing = Task { [writer, transport] in
            await writer.cancel()
            await transport.close()
        }
        closingTask = closing
        await closing.value
        closingTask = nil

        if let continuation = finishContinuation {
            finishContinuation = nil
            switch result {
            case .success(let text):
                continuation.resume(returning: text)
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }
}
