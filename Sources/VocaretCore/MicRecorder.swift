import AVFoundation

public enum AudioCaptureError: Error, LocalizedError {
    case microphoneUnavailable
    case formatUnsupported
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .microphoneUnavailable:
            return "No usable microphone input (is microphone permission granted?)"
        case .formatUnsupported:
            return "Unsupported audio format"
        case .tapCreationFailed(let status):
            return "Could not create system audio tap (OSStatus \(status))"
        case .aggregateCreationFailed(let status):
            return "Could not create aggregate audio device (OSStatus \(status))"
        case .ioProcFailed(let status):
            return "Could not start audio IO (OSStatus \(status))"
        }
    }
}

/// Captures the default microphone. Two modes:
/// - in-memory: converted on the fly to 16 kHz mono Float32 (the local speech format)
/// - to-file: written as a 16 kHz mono WAV with optional live callbacks
///
/// Both modes always run the input through an AVAudioConverter to a fixed
/// target format, so when the input device changes mid-recording (AirPods
/// connect, headset unplugged → `AVAudioEngineConfigurationChange`) we can
/// rebuild the converter for the new input format and keep recording into
/// the same buffer/file instead of silently stopping.
protocol DictationMicrophone: AnyObject {
    var level: Float { get }
    var onSamples: (@Sendable ([Float]) -> Void)? { get set }
    var onInterrupted: ((Error?) -> Void)? { get set }
    func startInMemory() throws
    func startToFile(url: URL) throws
    func stop() -> [Float]
    func snapshot() -> [Float]
    func activitySnapshot(tailSeconds: Double) -> RecordingActivitySnapshot
}

extension DictationMicrophone {
    func activitySnapshot() -> RecordingActivitySnapshot { activitySnapshot(tailSeconds: 1.5) }
}

public final class MicRecorder: DictationMicrophone {
    public static let transcriptionSampleRate: Double = 16_000

    public private(set) var isRunning = false
    public private(set) var writeFailures = 0
    public private(set) var conversionFailures = 0
    /// Called (on the main queue) if the engine had to be restarted after an
    /// audio-route change, or stopped because it could not be restarted.
    public var onInterrupted: ((Error?) -> Void)?

    /// Live input level, 0…1, perceptually scaled and lightly smoothed — what
    /// the recording animation reads at 60 fps. Written from the audio thread,
    /// read from the main thread; a plain atomic-ish Float behind a lock.
    public var level: Float {
        levelLock.lock(); defer { levelLock.unlock() }
        return _level
    }
    private var _level: Float = 0
    private let levelLock = NSLock()

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var file: AVAudioFile?
    private var samples: [Float] = []
    private let activityTailSeconds: Double
    private var activity: RecordingActivity
    private var _onSamples: (@Sendable ([Float]) -> Void)?
    private let sampleLock = NSLock()
    private var configObserver: NSObjectProtocol?

    public convenience init() { self.init(activityTailSeconds: 2) }

    init(activityTailSeconds: Double) {
        self.activityTailSeconds = activityTailSeconds
        activity = RecordingActivity(sampleRate: Self.transcriptionSampleRate, maximumTailSeconds: activityTailSeconds)
    }

    /// Incremental 16 kHz chunks, delivered on the audio callback thread.
    /// Consumers must return quickly and move network work to another task.
    public var onSamples: (@Sendable ([Float]) -> Void)? {
        get {
            sampleLock.lock(); defer { sampleLock.unlock() }
            return _onSamples
        }
        set {
            sampleLock.lock(); defer { sampleLock.unlock() }
            _onSamples = newValue
        }
    }

    public func startInMemory() throws {
        try start(fileURL: nil)
    }

    public func startToFile(url: URL) throws {
        try start(fileURL: url)
    }

    private func start(fileURL: URL?) throws {
        guard !isRunning else { return }
        writeFailures = 0
        conversionFailures = 0
        sampleLock.lock()
        samples.removeAll()
        activity = RecordingActivity(sampleRate: Self.transcriptionSampleRate, maximumTailSeconds: activityTailSeconds)
        sampleLock.unlock()

        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.microphoneUnavailable
        }

        let target: AVAudioFormat
        if let fileURL {
            // Store the recognition format once: smaller WAV files and no
            // second resampling pass for live meeting transcription.
            guard let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.transcriptionSampleRate,
                channels: 1,
                interleaved: false
            ) else { throw AudioCaptureError.formatUnsupported }
            file = try AVAudioFile(
                forWriting: fileURL,
                settings: mono.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            target = mono
        } else {
            guard let transcription = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.transcriptionSampleRate,
                channels: 1,
                interleaved: false
            ) else { throw AudioCaptureError.formatUnsupported }
            target = transcription
        }
        targetFormat = target
        guard let converter = AVAudioConverter(from: inputFormat, to: target) else {
            file = nil
            throw AudioCaptureError.formatUnsupported
        }
        self.converter = converter

        try installTapAndStart(engine)
        self.engine = engine
        isRunning = true
        observeConfigurationChanges(of: engine)
    }

    private func installTapAndStart(_ engine: AVAudioEngine) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.process(buffer: buffer)
        }
        engine.prepare()
        try engine.start()
    }

    private func observeConfigurationChanges(of engine: AVAudioEngine) {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    /// The engine stops on route changes; rebuild the converter for the new
    /// input format and restart so the recording continues.
    private func handleConfigurationChange() {
        guard isRunning, let engine, let targetFormat else { return }
        engine.inputNode.removeTap(onBus: 0)
        let newFormat = engine.inputNode.outputFormat(forBus: 0)
        guard newFormat.sampleRate > 0, newFormat.channelCount > 0,
              let newConverter = AVAudioConverter(from: newFormat, to: targetFormat) else {
            Log.error("Mic route changed to an unusable format; recording stopped")
            onInterrupted?(AudioCaptureError.microphoneUnavailable)
            return
        }
        converter = newConverter
        do {
            try installTapAndStart(engine)
            Log.info("Mic route changed (\(Int(newFormat.sampleRate)) Hz, \(newFormat.channelCount) ch); recording continues")
            onInterrupted?(nil)
        } catch {
            Log.error("Mic engine restart failed: \(error.localizedDescription)")
            onInterrupted?(error)
        }
    }

    private func process(buffer: AVAudioPCMBuffer) {
        updateLevel(from: buffer)
        guard let converter else { return }
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            return
        }

        // Feed exactly this buffer, then report "no data for now" so the
        // converter keeps its resampling state alive for the next tap callback.
        var consumed = false
        var conversionError: NSError?
        let conversionStatus = converter.convert(to: converted, error: &conversionError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if conversionStatus == .error {
            conversionFailures += 1
            return
        }
        guard converted.frameLength > 0 else { return }

        if let file {
            do {
                try file.write(from: converted)
            } catch {
                writeFailures += 1
                Log.error("Mic file write failed: \(error.localizedDescription)")
            }
        }
        if let channelData = converted.floatChannelData {
            let chunk = Array(UnsafeBufferPointer(
                start: channelData[0],
                count: Int(converted.frameLength)
            ))
            sampleLock.lock()
            if file == nil {
                samples.append(contentsOf: chunk)
            }
            activity.append(chunk)
            let onSamples = _onSamples
            sampleLock.unlock()
            onSamples?(chunk)
        }
    }

    private func updateLevel(from buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        let data = UnsafeBufferPointer(start: channels[0], count: count)
        for sample in data { sum += sample * sample }
        let rms = (sum / Float(count)).squareRoot()
        // dBFS → 0…1 over a −50 dB window, then a gentle curve so quiet speech
        // still moves the bars visibly.
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = max(0, min(1, (db + 50) / 50))
        let shaped = pow(normalized, 0.8)
        levelLock.lock()
        // Fast attack, slower release — reads as "alive" without flicker.
        _level = shaped > _level ? shaped : _level * 0.85 + shaped * 0.15
        levelLock.unlock()
    }

    /// A copy of everything captured so far, without stopping. Used to start
    /// transcribing while the user is still holding the hotkey.
    public func snapshot() -> [Float] {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return samples
    }

    /// A bounded tail plus streaming counters for cheap pause polling.
    func activitySnapshot(tailSeconds: Double = 1.5) -> RecordingActivitySnapshot {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return activity.snapshot(tailSeconds: tailSeconds)
    }

    /// Stops capture. Returns the accumulated 16 kHz samples (in-memory mode)
    /// or an empty array (file mode — the WAV is already on disk).
    @discardableResult
    public func stop() -> [Float] {
        guard isRunning else { return [] }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
        targetFormat = nil
        file = nil
        isRunning = false
        onInterrupted = nil
        levelLock.lock(); _level = 0; levelLock.unlock()

        sampleLock.lock()
        defer { sampleLock.unlock() }
        let result = samples
        samples = []
        activity = RecordingActivity(sampleRate: Self.transcriptionSampleRate, maximumTailSeconds: activityTailSeconds)
        _onSamples = nil
        return result
    }
}
