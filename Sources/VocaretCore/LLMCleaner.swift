import Foundation

/// Thread-safe holder so the spawned llama-server can be terminated
/// synchronously from `applicationWillTerminate` (outside the actor).
final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var pid: pid_t?
    private var adopted = false

    /// Track a server we spawned. Its PID is persisted so a later app launch
    /// can reap it if this one crashes or is force-quit.
    func set(_ newProcess: Process, pidFile: URL) {
        lock.lock()
        defer { lock.unlock() }
        process = newProcess
        pid = newProcess.processIdentifier
        adopted = false
        try? String(newProcess.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)
    }

    /// Track a server started by a previous app instance (found via pidfile +
    /// healthy port) so the idle timer can still shut it down.
    func adopt(pid adoptedPid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        process = nil
        pid = adoptedPid
        adopted = true
    }

    /// True when the tracked server belongs to another Vocaret process (the
    /// running menu-bar app) rather than one this process spawned.
    var isAdopted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return adopted
    }

    /// Whether anything is tracked at all (spawned or adopted).
    var hasTarget: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process != nil || pid != nil
    }

    func terminate() {
        lock.lock()
        defer { lock.unlock() }
        if let process, process.isRunning {
            process.terminate()
        } else if let pid, kill(pid, 0) == 0 {
            kill(pid, SIGTERM)
        }
        process = nil
        pid = nil
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        if let process { return process.isRunning }
        if let pid { return kill(pid, 0) == 0 }
        return false
    }
}

/// Cleans dictation and structures meeting transcripts with a local LLM.
///
/// RAM strategy: `llama-server` is spawned on first use and told to sleep
/// (unload the model, ~80 MB resident) after a few idle minutes, so the
/// ~4.6 GB it needs awake is occupied only around actual work.
/// Every public method degrades gracefully — on any failure the original
/// text is returned unchanged and the pipeline continues.
public actor LLMCleaner {
    public static let shared = LLMCleaner()

    nonisolated let processBox = ProcessBox()
    private var idleShutdownTask: Task<Void, Never>?
    private var ownedWorkload: Workload?

    private enum Workload {
        case general, meetingNotes

        var contextTokens: Int {
            self == .meetingNotes ? LLMCleaner.meetingContextTokens : LLMCleaner.contextTokens
        }
    }

    /// Idle seconds after which llama-server unloads the model but keeps the
    /// process and port alive (`--sleep-idle-seconds`). Measured on an M3 Pro
    /// with Qwen3-4B: awake 4.6 GB RSS, asleep 80 MB; a request that wakes it
    /// takes ~2.6 s vs ~3.3 s for a fresh spawn — and `warmUp()` at recording
    /// start hides that anyway. So the model sleeps quickly, and the process
    /// itself is only killed after a long idle (or on quit).
    private var sleepAfterSeconds: Int { SettingsStore.shared.cleanDictation ? 300 : 120 }
    /// True once a server that accepted `--sleep-idle-seconds` became healthy.
    /// Builds that reject it never free the model on their own, so there the
    /// process itself must still be killed after a short idle.
    private var serverCanSleep = false
    private var idleTimeout: TimeInterval {
        serverCanSleep ? 3600 : (SettingsStore.shared.cleanDictation ? 600 : 120)
    }
    private let startupTimeout: TimeInterval = 90

    public init() {}

    /// Kill the spawned server immediately (used on app quit). The pidfile is
    /// only ours to delete if we track a server — a CLI run must not erase the
    /// menu-bar app's pidfile just because it exits.
    public nonisolated func terminateServerNow() {
        guard processBox.hasTarget else { return }
        processBox.terminate()
        try? FileManager.default.removeItem(at: Self.pidFile)
    }

    /// For the headless CLI modes (`--coach`, `--selftest`): shut down only a
    /// server this process spawned. One adopted from the running menu-bar app
    /// stays up — killing it would fail the app's in-flight cleanup.
    public nonisolated func terminateOwnedServer() {
        guard !processBox.isAdopted else { return }
        terminateServerNow()
    }

    /// Long recordings do not need to keep the local notes/dictation model
    /// resident. A server working on an existing request can finish normally.
    func releaseIdleServerForMeeting() {
        guard inFlightRequests == 0, startupTask == nil, processBox.hasTarget, !processBox.isAdopted else { return }
        idleShutdownTask?.cancel()
        idleShutdownTask = nil
        terminateOwnedServer()
    }

    /// Finished notes do not need an awake inference server. Leave an external
    /// server or one working on Coach/cleanup alone.
    func finishMeetingNotes() {
        guard ownedWorkload == .meetingNotes else { return }
        releaseIdleServerForMeeting()
    }

    private static var pidFile: URL {
        SettingsStore.shared.appSupportDir.appendingPathComponent("llama-server.pid")
    }

    /// PID recorded by a previous app instance, if that process is still a
    /// live llama-server (guards against PID reuse by checking the command).
    private static func stalePid() -> pid_t? {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        // KERN_PROCARGS2 layout: argc (Int32) then NUL-separated exec path + args.
        let path = String(decoding: buffer.dropFirst(4).prefix { $0 != 0 }, as: UTF8.self)
        return path.hasSuffix("llama-server") ? pid : nil
    }

    /// Called at app launch: a server left behind by a crashed/force-quit
    /// instance is holding ~2.5 GB — kill it rather than silently adopting it.
    public nonisolated func reapStaleServer() {
        guard let pid = Self.stalePid() else {
            try? FileManager.default.removeItem(at: Self.pidFile)
            return
        }
        Log.info("Reaping llama-server (pid \(pid)) left by a previous instance")
        kill(pid, SIGTERM)
        try? FileManager.default.removeItem(at: Self.pidFile)
    }

    /// Start the server and prime the prompt cache with the dictation system
    /// prompt, without waiting. Called when a recording STARTS, so by the time
    /// speech recognition is done the ~2.5 s cold path has already been paid in the
    /// background. Harmless if the server is already up.
    public nonisolated func warmUp() {
        Task {
            _ = try? await self.chat(
                system: LLMPrompts.dictationSystem + LLMPrompts.vocabularyHint(terms: Vocabulary.shared.terms),
                user: ".",
                maxTokens: 1
            )
        }
    }

    /// Cheap check for the UI: is a llama-server binary installed at all?
    public nonisolated static func serverBinaryPresent() -> Bool {
        ["/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server", "/opt/local/bin/llama-server"]
            .contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Generic completion for features other than cleanup (the speaking coach).
    /// Returns nil when the server is unavailable or the answer was empty.
    public func generate(system: String, user: String, maxTokens: Int = 1500) async -> String? {
        do {
            let output = try await chat(system: system, user: user, maxTokens: maxTokens)
            return output.text.isEmpty ? nil : output.text
        } catch {
            Log.warn("LLM generation skipped: \(error.localizedDescription)")
            return nil
        }
    }

    public func cleanDictation(_ text: String) async -> String {
        await processDictation(text).text
    }

    func processDictation(_ text: String) async -> DictationCleanupResult {
        guard !text.isEmpty else { return DictationCleanupResult(text: text, failure: nil) }
        do {
            let output = try await chat(
                system: LLMPrompts.dictationSystem
                    + LLMPrompts.vocabularyHint(terms: Vocabulary.shared.terms),
                user: LLMPrompts.dictationUser(text),
                maxTokens: 4096,
                timeout: DictationCleanup.timeout(for: text)
            )
            // A truncated cleanup would silently lose the tail of what the
            // user said — prefer the raw transcript in that case.
            guard !output.text.isEmpty, !output.truncated else {
                return DictationCleanupResult(text: text, failure: .incomplete)
            }
            // And a small model sometimes translates the text or answers it
            // instead of correcting it. Both are worse than doing nothing.
            guard CleanupGuard.isSafe(original: text, cleaned: output.text) else {
                Log.warn("Discarded LLM cleanup: output was not a correction of the input")
                return DictationCleanupResult(text: text, failure: .rejected)
            }
            return DictationCleanupResult(text: output.text, failure: nil)
        } catch {
            Log.warn("Dictation cleanup skipped: \(error.localizedDescription)")
            return DictationCleanupResult(text: text, failure: .unavailable)
        }
    }

    /// llama-server context window we start with (`-c`). Everything below is
    /// budgeted against it so long meetings never overflow silently.
    static let contextTokens = 16_384
    static let meetingContextTokens = 8_192
    /// Conservative tokens-per-byte for Czech+English mixed text (Czech
    /// tokenizes at ~2.6 tokens/word). Used only for budgeting.
    static func estimatedTokens(_ text: String) -> Int { text.utf8.count / 2 + 1 }

    /// Compatibility entry point for local-only CLI self-tests. The application
    /// uses MeetingNotesGenerator with an explicit settings snapshot instead.
    public func structureMeeting(markdownTranscript: String) async -> String? {
        let generator = MeetingNotesGenerator(localCompletion: { system, user, maxTokens, timeout in
            try await self.completeMeetingNotes(system: system, user: user, maxTokens: maxTokens, timeout: timeout)
        })
        let result = await generator.generate(markdownTranscript: markdownTranscript, provider: .local)
        return result.isComplete ? result.markdown : nil
    }

    /// A partial model response is a failure, not a completed summary. The
    /// generator retains earlier part notes and the caller retains raw audio/text.
    func completeMeetingNotes(system: String, user: String, maxTokens: Int, timeout: TimeInterval) async throws -> String {
        let instructions = system + """

        Use each speaker label exactly as written. Include a person's role, an owner, a deadline or
        a condition only where the supplied text explicitly states it. Omit unsupported details.
        """
        let availableTokens = Self.meetingContextTokens - Self.estimatedTokens(instructions + user) - 512
        guard availableTokens >= 512 else { throw MeetingNotesFailure.transcriptTooLarge }
        let output = try await chat(
            system: instructions, user: user, maxTokens: min(maxTokens, availableTokens), timeout: timeout,
            workload: .meetingNotes
        )
        guard !output.truncated, !output.text.isEmpty else { throw MeetingNotesFailure.incompleteResponse }
        return output.text
    }

    static let truncationNote = "\n\n_(Output truncated: model context limit reached.)_"

    /// Split a Markdown transcript at turn boundaries (blank lines) into slices
    /// whose estimated token count stays under `maxTokens`.
    static func slices(_ transcript: String, maxTokens: Int) -> [String] {
        let turns = transcript.components(separatedBy: "\n\n")
        var slices: [String] = []
        var current = ""
        for turn in turns {
            let candidate = current.isEmpty ? turn : current + "\n\n" + turn
            if !current.isEmpty, estimatedTokens(candidate) > maxTokens {
                slices.append(current)
                current = turn
            } else {
                current = candidate
            }
        }
        if !current.isEmpty { slices.append(current) }
        return slices
    }

    // MARK: - OpenAI-compatible chat call

    private struct ChatRequest: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }

        let messages: [Message]
        let temperature: Double
        let max_tokens: Int
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }

            let message: Message
            let finish_reason: String?
        }

        let choices: [Choice]
    }

    struct ChatOutput {
        var text: String
        var truncated: Bool
    }

    private var inFlightRequests = 0

    private func chat(
        system: String, user: String, maxTokens: Int, timeout: TimeInterval = 900, workload: Workload = .general
    ) async throws -> ChatOutput {
        // Re-arm the idle timer on EVERY exit (success, HTTP error, timeout) once
        // the last concurrent request finishes — otherwise a failed request
        // could leave the 2.5 GB server resident forever.
        inFlightRequests += 1
        defer {
            inFlightRequests -= 1
            if inFlightRequests == 0 { scheduleIdleShutdown() }
        }
        try await ensureServerRunning(workload: workload)
        try Task.checkCancellation()

        // A Coach request may reuse a running meeting server. Budget against
        // its actual context without spawning a second copy of the model.
        let outputTokens: Int
        if ownedWorkload == .meetingNotes {
            let available = Self.meetingContextTokens - Self.estimatedTokens(system + user) - 512
            guard available >= 256 else { throw LLMError.badResponse }
            outputTokens = min(max(256, maxTokens), available)
        } else {
            outputTokens = max(256, maxTokens)
        }

        let port = SettingsStore.shared.llmPort
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.httpBody = try JSONEncoder().encode(ChatRequest(
            messages: [
                .init(role: "system", content: system),
                .init(role: "user", content: user),
            ],
            temperature: 0.3,
            max_tokens: outputTokens
        ))

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            Log.warn("llama-server HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
            throw LLMError.badResponse
        }

        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        let choice = decoded.choices.first
        return ChatOutput(
            text: choice?.message.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            truncated: choice?.finish_reason == "length"
        )
    }

    // MARK: - Server lifecycle

    public enum LLMError: Error, LocalizedError {
        case serverBinaryNotFound
        case modelNotFound
        case serverDidNotStart
        case badResponse

        public var errorDescription: String? {
            switch self {
            case .serverBinaryNotFound:
                return "llama-server not found — run scripts/setup_llm.sh"
            case .modelNotFound:
                return "No GGUF model found — run scripts/setup_llm.sh"
            case .serverDidNotStart:
                return "llama-server did not become healthy in time"
            case .badResponse:
                return "llama-server returned an error response"
            }
        }
    }

    /// Share a single startup while allowing each request to stop waiting at its own deadline.
    private var startupTask: Task<Void, Never>?
    private var startupWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    private func ensureServerRunning(workload: Workload) async throws {
        idleShutdownTask?.cancel()
        idleShutdownTask = nil

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    waiter.resume(throwing: CancellationError())
                    return
                }
                startupWaiters[id] = waiter
                if startupTask == nil {
                    startupTask = Task { await runStartup(workload: workload) }
                }
            }
        } onCancel: {
            Task { await self.cancelStartupWaiter(id) }
        }
    }

    private func cancelStartupWaiter(_ id: UUID) {
        startupWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func runStartup(workload: Workload) async {
        let result: Result<Void, Error>
        do {
            try await startServerIfNeeded(workload: workload)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        let waiters = startupWaiters.values
        startupWaiters.removeAll()
        startupTask = nil
        for waiter in waiters { waiter.resume(with: result) }
        if workload == .meetingNotes, waiters.isEmpty { finishMeetingNotes() }
    }

    private func startServerIfNeeded(workload: Workload) async throws {
        if await healthy() {
            // Someone is serving on our port. If it's a server one of our
            // instances started, adopt it so the idle timer can still kill it.
            if !processBox.isRunning {
                ownedWorkload = nil
                if let pid = Self.stalePid() { processBox.adopt(pid: pid) }
            }
            return
        }

        let (serverPath, modelPath) = try resolvePaths()
        Log.info("Starting llama-server (\(modelPath))…")

        ownedWorkload = nil
        var baseArguments = [
            "-m", modelPath,
            "--host", "127.0.0.1",
            "--port", String(SettingsStore.shared.llmPort),
            "-c", String(workload.contextTokens),
            "-ngl", "99",
            "--jinja",
        ]
        var tuningArguments = ["-fa", "on", "--sleep-idle-seconds", String(sleepAfterSeconds)]
        if workload == .meetingNotes {
            // Notes requests are sequential. One slot and a smaller physical
            // prefill batch cut Metal allocations. Disable the separate RAM
            // prompt cache without disabling the active slot's prefix reuse.
            baseArguments += ["-np", "1", "-b", "512", "-ub", "128"]
            tuningArguments += ["-cram", "0"]
        }
        // Older servers can reject optional cache, flash attention or sleep
        // flags. Retain the small context and batch with those builds too.

        for arguments in [baseArguments + tuningArguments, baseArguments] {
            let isTuned = arguments.count > baseArguments.count
            let process = Process()
            process.executableURL = URL(fileURLWithPath: serverPath)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            processBox.set(process, pidFile: Self.pidFile)

            let deadline = Date().addingTimeInterval(startupTimeout)
            var exitedOnItsOwn = false
            while Date() < deadline {
                if await healthy() {
                    serverCanSleep = isTuned
                    ownedWorkload = workload
                    Log.info("llama-server ready\(isTuned ? "" : " (basic flags — no sleep support)")")
                    return
                }
                if !process.isRunning {
                    exitedOnItsOwn = true
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            // Retry only when the child died on its own: a build that rejects
            // the tuning flags exits immediately. A SIGTERM means we (quit, or
            // the idle timer) killed it — respawning then would leave an
            // orphaned server behind a quitting app.
            let killedBySignal = !process.isRunning && process.terminationReason == .uncaughtSignal
            processBox.terminate()
            if exitedOnItsOwn, isTuned, !killedBySignal {
                Log.warn("llama-server rejected tuning flags — retrying with the basic ones")
                continue
            }
            break
        }
        throw LLMError.serverDidNotStart
    }

    private func healthy() async -> Bool {
        let port = SettingsStore.shared.llmPort
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request) else {
            return false
        }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Executable, and not writable by other users (which would let a
    /// non-admin process swap in its own binary and inherit our TCC grants).
    static func isSafeExecutable(_ path: String, fileManager: FileManager) -> Bool {
        guard fileManager.isExecutableFile(atPath: path),
              let attributes = try? fileManager.attributesOfItem(atPath: path),
              let permissions = attributes[.posixPermissions] as? NSNumber,
              let owner = attributes[.ownerAccountID] as? NSNumber else { return false }
        let worldWritable = permissions.uint16Value & 0o002 != 0
        let groupWritable = permissions.uint16Value & 0o020 != 0
        let ownedByRootOrUs = owner.uint32Value == 0 || owner.uint32Value == getuid()
        return !worldWritable && !groupWritable && ownedByRootOrUs
    }

    private func resolvePaths() throws -> (server: String, model: String) {
        let settings = SettingsStore.shared
        let fileManager = FileManager.default

        // This process holds Accessibility, Microphone and System Audio grants,
        // so it must not launch an arbitrary binary named by a preference.
        // Only known llama.cpp install locations are accepted, and the file
        // must be owned by root or the current user and not world-writable.
        let allowedServers = [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
            "/opt/local/bin/llama-server",
        ]
        var candidates = allowedServers
        if let configured = settings.llamaServerPath {
            let resolved = URL(fileURLWithPath: configured).standardizedFileURL.path
            if allowedServers.contains(resolved) {
                candidates = [resolved] + allowedServers
            } else {
                Log.warn("Ignoring llamaServerPath '\(configured)': not an allowed llama-server location")
            }
        }
        guard let server = candidates.first(where: { Self.isSafeExecutable($0, fileManager: fileManager) }) else {
            throw LLMError.serverBinaryNotFound
        }

        var model = settings.llmModelPath
        if model == nil || !fileManager.fileExists(atPath: model!) {
            model = try? fileManager
                .contentsOfDirectory(at: settings.modelsDir, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "gguf" }?
                .path
        }
        guard let model, fileManager.fileExists(atPath: model) else {
            throw LLMError.modelNotFound
        }
        return (server, model)
    }

    private func scheduleIdleShutdown() {
        idleShutdownTask?.cancel()
        let idleTimeout = self.idleTimeout
        idleShutdownTask = Task { [processBox] in
            try? await Task.sleep(nanoseconds: UInt64(idleTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            Log.info("llama-server idle timeout — shutting down to free RAM")
            processBox.terminate()
        }
    }
}
