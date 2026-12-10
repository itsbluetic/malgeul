import Foundation

final class SonioxService: NSObject, URLSessionWebSocketDelegate {
    private let url: URL

    init(url: URL = SonioxStreamingSession.defaultURL) {
        self.url = url
        super.init()
    }

    /// `onProgress` (called in order on a private serial queue, only when the value grows, so the receive
    /// loop never waits on caller code) reports how far the server has got: the largest audio position it reported — any token's `end_ms` (final or not) or
    /// `total_audio_proc_ms` — divided by the audio duration, clamped to 0...1.
    func transcribe(
        audioData: Data,
        apiKey: String,
        language: String,
        onProgress: ((Double) -> Void)? = nil
    ) async throws -> String {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: authorizedRequest(url: url, apiKey: apiKey))
        task.resume()

        // Overall deadline even when every send succeeds: the server may never send `finished`.
        // Measured 2026-12-10: the batch takes about real time (64s of audio → 56s, 9s → 6s),
        // so the limit scales with the audio length instead of a fixed cap.
        let audioSeconds = Double(audioData.count) / 32000
        let deadlineSeconds = max(20, audioSeconds * 1.5 + 15)
        let deadline = DeadlineFlag()
        let deadlineTimer = Task {
            try? await Task.sleep(nanoseconds: UInt64(deadlineSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            deadline.fire()
            task.cancel(with: .normalClosure, reason: nil)
        }
        defer { deadlineTimer.cancel() }

        // 1. Send config
        let langHints = language == "ko" ? ["ko", "en"] : ["en", "ko"]
        let config: [String: Any] = [
            "model": "stt-rt-v6",
            "audio_format": "pcm_s16le",
            "sample_rate": 16000,
            "num_channels": 1,
            "language_hints": langHints
        ]
        let configData = try JSONSerialization.data(withJSONObject: config)
        let configString = String(data: configData, encoding: .utf8)!
        // A failed audio send never ends in success: the server may have sent an error frame (e.g. 402)
        // just before closing, so only that frame is awaited for a short grace period below.
        // If only the finish frame failed, all audio arrived and a `finished` response still counts.
        var sendError: Error?
        var onlyFinishFrameFailed = false

        // Frames are read as they arrive, so progress shows while audio is still uploading. The outcome
        // logic below consumes them in order only after sending, exactly as a direct `receive()` there
        // would: the queue ends with the receive error, which the deadline/grace cancellation triggers.
        // Only frames the outcome logic acts on are queued, so a stalled upload can't grow the buffer.
        let audioMs = audioSeconds * 1000
        let reporter = onProgress.map(ProgressReporter.init)
        let (frames, frameSink) = AsyncStream.makeStream(of: Result<URLSessionWebSocketTask.Message, Error>.self)
        let receiver = Task {
            var reportedProgress = 0.0
            while true {
                do {
                    let message = try await task.receive()
                    // Binary and unparsable frames are skipped by the outcome logic as well
                    guard case .string(let text) = message,
                          let data = text.data(using: .utf8),
                          let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        continue
                    }
                    if let reporter, audioMs > 0 {
                        let progress = Self.progress(of: response, audioMs: audioMs)
                        if progress > reportedProgress {
                            reportedProgress = progress
                            reporter.report(progress)
                        }
                    }
                    if Self.affectsOutcome(response) {
                        frameSink.yield(.success(message))
                    }
                } catch {
                    frameSink.yield(.failure(error))
                    break
                }
            }
            frameSink.finish()
        }
        // Every exit closes the socket, which ends the receiver's pending receive
        defer {
            receiver.cancel()
            task.cancel(with: .normalClosure, reason: nil)
        }

        do {
            try await task.send(.string(configString))

            // 2. Send audio data in chunks
            let chunkSize = 32000 // ~1 second of 16kHz 16-bit mono
            var offset = 0
            while offset < audioData.count {
                let end = min(offset + chunkSize, audioData.count)
                let chunk = audioData.subdata(in: offset..<end)
                try await task.send(.data(chunk))
                offset = end
            }
        } catch {
            sendError = error
        }

        // 3. Send finish signal (empty string)
        if sendError == nil {
            do {
                try await task.send(.string(""))
            } catch {
                sendError = error
                onlyFinishFrameFailed = true
            }
        }

        // After a send failure, give the receive side a bounded grace period: cancelling the socket
        // ends the pending receive, which then reports the send error.
        let graceTimer: Task<Void, Never>? = sendError == nil ? nil : Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            task.cancel(with: .normalClosure, reason: nil)
        }
        defer { graceTimer?.cancel() }

        // 4. Receive responses and collect final tokens
        var finalTokens: [String] = []
        var finished = false
        var frameIterator = frames.makeAsyncIterator()

        while !finished {
            let message: URLSessionWebSocketTask.Message
            do {
                // The receiver always queues the receive error before ending the stream
                guard let frame = await frameIterator.next() else {
                    throw SonioxStreamingSession.StreamingError.connectionFailed("receive ended")
                }
                // Past the deadline nothing queued may decide the result (a direct receive would fail
                // then); the catch below turns this into `.timeout`
                if deadline.hasFired {
                    throw SonioxStreamingSession.StreamingError.timeout
                }
                message = try frame.get()
            } catch {
                if deadline.hasFired {
                    session.invalidateAndCancel()
                    throw SonioxStreamingSession.StreamingError.timeout
                }
                // Connection closed by server (a 402 on the handshake means the balance is gone)
                if isBalanceExhaustedResponse(task.response) {
                    task.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                    throw SonioxStreamingSession.StreamingError.balanceExhausted(errorType: nil, message: nil)
                }
                // 401/403 on the handshake: the key was rejected, retrying won't help
                if let status = authRejectedStatus(task.response) {
                    task.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                    throw SonioxStreamingSession.StreamingError.authRejected("http=\(status)")
                }
                task.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
                if let sendError {
                    throw sendError
                }
                // The connection ended without `finished`: the transcript is incomplete, never a success
                throw SonioxStreamingSession.StreamingError.connectionFailed(error.localizedDescription)
            }

            switch message {
            case .string(let text):
                guard let data = text.data(using: .utf8),
                      let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }

                if let exhausted = balanceExhaustedError(from: response) {
                    task.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                    throw exhausted
                }
                // A 401/403 frame also wins over a send failure (retrying with that key won't help)
                if isAuthErrorCode(response["error_code"]) {
                    task.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                    throw SonioxStreamingSession.StreamingError.authRejected("code=\(response["error_code"].map { "\($0)" } ?? "-")")
                }

                // After a failed audio send, other frames are ignored during the grace period; the outcome is
                // a 402/401/403 or, when the grace period ends or the receive fails, the send error
                if sendError != nil, !onlyFinishFrameFailed {
                    continue
                }

                // Any other error frame fails the batch transcription (tokens received so far are incomplete)
                if response["error_code"] != nil || response["error_message"] != nil {
                    let code = response["error_code"].map { "\($0)" } ?? "-"
                    let errorMessage = response["error_message"] as? String ?? ""
                    task.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                    if isAuthErrorCode(response["error_code"]) {
                        throw SonioxStreamingSession.StreamingError.authRejected("code=\(code)")
                    }
                    throw SonioxStreamingSession.StreamingError.server("\(code) \(errorMessage)")
                }

                if let tokens = response["tokens"] as? [[String: Any]] {
                    for token in tokens {
                        if let isFinal = token["is_final"] as? Bool, isFinal,
                           let tokenText = token["text"] as? String {
                            finalTokens.append(tokenText)
                        }
                    }
                }

                if let isFinished = response["finished"] as? Bool, isFinished {
                    finished = true
                }

            case .data:
                // Binary responses not expected, skip
                break

            @unknown default:
                break
            }
        }

        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        return finalTokens.joined()
    }

    /// Whether the outcome logic in `transcribe` acts on this response: an error frame (402 included,
    /// which needs `error_code`), `finished: true`, or a final token with text. Others only carry progress.
    private static func affectsOutcome(_ response: [String: Any]) -> Bool {
        if response["error_code"] != nil || response["error_message"] != nil { return true }
        if let isFinished = response["finished"] as? Bool, isFinished { return true }
        if let tokens = response["tokens"] as? [[String: Any]] {
            return tokens.contains { token in
                (token["is_final"] as? Bool) == true && token["text"] is String
            }
        }
        return false
    }

    /// Furthest audio position a response reports — any token's `end_ms` (final or not) or
    /// `total_audio_proc_ms` — over the audio duration, clamped to 0...1.
    private static func progress(of response: [String: Any], audioMs: Double) -> Double {
        var processedMs = (response["total_audio_proc_ms"] as? NSNumber)?.doubleValue ?? 0
        if let tokens = response["tokens"] as? [[String: Any]] {
            for token in tokens {
                if let endMs = (token["end_ms"] as? NSNumber)?.doubleValue {
                    processedMs = max(processedMs, endMs)
                }
            }
        }
        return min(1, max(0, processedMs / audioMs))
    }

    // URLSessionWebSocketDelegate - allow connection
    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {}

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {}
}

/// Runs a progress callback on its own serial queue, in order, so the receive loop never blocks on it.
private final class ProgressReporter: @unchecked Sendable {
    private let callback: (Double) -> Void
    private let queue = DispatchQueue(label: "com.anmen.malgeul.soniox-batch-progress")

    init(_ callback: @escaping (Double) -> Void) {
        self.callback = callback
    }

    func report(_ progress: Double) {
        queue.async { self.callback(progress) }
    }
}

// MARK: - Streaming Session

/// Streams audio to Soniox while recording so the transcript is ready right after stop.
/// After a mid-recording failure the controller opens a new session and replays the whole recording
/// into it before the live chunks (`AudioRecorder.switchChunkSink`), so a session may start far behind
/// real time; `finish()`'s timeout grows with that unprocessed backlog and `observeProgress` reports
/// how far the server has caught up.
/// All mutable state is confined to `queue`; sends are issued one at a time to preserve order.
final class SonioxStreamingSession: @unchecked Sendable {
    static let defaultURL = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    private let url: URL
    private let chunkBytes = 3200 // ~100ms of 16kHz 16-bit mono
    private let replayFrameBytes = 32000 // ~1s, for a replayed backlog
    private let finishTimeout: TimeInterval = 15
    private let sendFailureGrace: TimeInterval = 1

    private let apiKey: String
    private let language: String
    private let queue = DispatchQueue(label: "com.anmen.malgeul.soniox-stream")

    /// Called once on the main queue when the connection fails before `finish()` (while recording).
    /// Set before `start()`.
    var onFailure: ((Error) -> Void)?
    /// Diagnostic log lines (called on the session queue). Set before `start()`.
    var onLog: ((String) -> Void)?
    /// Called once on the main queue when the first server frame (a transcription response or a pong)
    /// arrives: the server is really working on this stream, not just the local socket being open.
    /// Set before `start()`.
    var onFirstServerFrame: (() -> Void)?

    // Queue-confined state
    private var urlSession: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pendingAudio = Data()
    private var outbox = MessageQueue()
    /// Audio bytes of the frame currently being sent (left the outbox, not yet in `sentBytes`).
    private var inFlightAudioBytes = 0
    /// Uptime of the last server frame, or of `start()` before any arrived (liveness).
    private var lastServerFrameAt = 0.0
    private var didReceiveServerFrame = false
    private var pingID = 0
    /// Pings whose send completed, by id → uptime when sent; a pong removes its id and older ones.
    private var unansweredPings: [Int: TimeInterval] = [:]
    /// Highest pong id seen: a pong may be handled before its ping's send completion.
    private var highestPongID = 0
    /// Uptime when the end-of-audio frame's send completed (nil until then).
    private var endFrameSentAt: TimeInterval?
    /// Uptime when the send in flight started (nil when idle): a send that never completes means a stuck socket.
    private var sendStartedAt: TimeInterval?
    /// Uptime when `processedMs` last advanced (or `start()`).
    private var processedAdvancedAt = 0.0
    /// While recording, a ping every `pingInterval` makes the server answer (pong) even during silence,
    /// so a stalled connection shows up as missing frames (see `liveness()`).
    private let pingInterval: TimeInterval = 4
    private var isSending = false
    private var sendFailure: Error?
    /// The failed send was the finish frame: all audio was sent, so a `finished` response still succeeds.
    private var sendFailedOnFinishFrameOnly = false
    private var isFinishing = false
    private var isClosed = false
    private var isServerFinished = false
    private var finalTokens: [String] = []
    private var failure: StreamingError?
    private var continuation: CheckedContinuation<String, Error>?
    private var startTime: Date?
    private var sentBytes = 0
    private var didLogFirstResponse = false
    /// Audio accepted by `append` (bytes), including a replayed backlog.
    private var appendedBytes = 0
    /// Furthest audio position the server reported: any token's `end_ms` (final or not) or `total_audio_proc_ms`.
    private var processedMs = 0.0
    private var progressHandler: ((Double) -> Void)?

    init(apiKey: String, language: String, url: URL = SonioxStreamingSession.defaultURL) {
        self.apiKey = apiKey
        self.language = language
        self.url = url
    }

    /// Opens the WebSocket and queues the config message as the first message.
    func start() {
        queue.async { [self] in
            guard task == nil, !isClosed else { return }
            startTime = Date()
            lastServerFrameAt = ProcessInfo.processInfo.systemUptime
            processedAdvancedAt = lastServerFrameAt
            onLog?("stream start")

            let langHints = language == "ko" ? ["ko", "en"] : ["en", "ko"]
            let config: [String: Any] = [
                "model": "stt-rt-v6",
                "audio_format": "pcm_s16le",
                "sample_rate": 16000,
                "num_channels": 1,
                "language_hints": langHints
            ]
            guard let configData = try? JSONSerialization.data(withJSONObject: config),
                  let configString = String(data: configData, encoding: .utf8) else {
                fail(.connectionFailed("설정 메시지를 만들 수 없습니다."))
                return
            }

            let session = URLSession(configuration: .default)
            let webSocketTask = session.webSocketTask(with: authorizedRequest(url: url, apiKey: apiKey))
            urlSession = session
            task = webSocketTask
            webSocketTask.resume()

            outbox.append(.string(configString))
            pumpSend()
            receiveNext()
            schedulePing()
        }
    }

    /// Queues `{"type":"ping","id":N}` every `pingInterval` until `finish()` or close.
    private func schedulePing() {
        queue.asyncAfter(deadline: .now() + pingInterval) { [weak self] in
            guard let self, !self.isClosed, !self.isFinishing, self.failure == nil else { return }
            self.pingID += 1
            self.outbox.append(.string(#"{"type":"ping","id":"# + "\(self.pingID)}"))
            self.pumpSend()
            self.schedulePing()
        }
    }

    /// Accepts converted PCM from the audio tap thread. Order is preserved by the serial queue.
    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [self] in
            guard !isClosed, !isFinishing else { return }
            appendedBytes += data.count
            pendingAudio.append(data)
            // A replayed backlog goes out as ~1s frames; live audio as ~100ms frames. One copy of the
            // remainder at the end keeps a long replay linear.
            var offset = 0
            while pendingAudio.count - offset >= chunkBytes {
                let size = pendingAudio.count - offset >= 2 * replayFrameBytes ? replayFrameBytes : chunkBytes
                let start = pendingAudio.startIndex + offset
                outbox.append(.data(pendingAudio.subdata(in: start..<start + size)))
                offset += size
            }
            if offset > 0 {
                pendingAudio = Data(pendingAudio[(pendingAudio.startIndex + offset)...])
            }
            pumpSend()
        }
    }

    /// Flushes remaining audio, signals end of stream and waits for the final transcript.
    func finish() async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                if let failure {
                    close()
                    cont.resume(throwing: failure)
                    return
                }
                guard !isClosed, !isFinishing else {
                    cont.resume(throwing: StreamingError.closed)
                    return
                }
                isFinishing = true
                continuation = cont

                // Audio the server hasn't processed yet (unsent or still being worked through). A
                // reconnected session may be far behind, and the server works at about real time.
                let unsentBytes = pendingAudio.count + outbox.audioBytes + inFlightAudioBytes
                let backlogSeconds = max(0, Double(sentBytes + unsentBytes) / 32 - processedMs) / 1000
                let timeout = finishTimeout + backlogSeconds * 1.5

                if !pendingAudio.isEmpty {
                    outbox.append(.data(pendingAudio))
                    pendingAudio = Data()
                }
                outbox.append(.string(""))
                pumpSend()

                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    // After a send failure the grace timer decides the outcome (402 or the send error)
                    guard let self, self.sendFailure == nil else { return }
                    self.fail(.timeout)
                }
            }
        }
    }

    /// Closes the socket immediately and discards everything.
    func cancel() {
        queue.async { [self] in
            cancelOnQueue()
        }
    }

    /// For a replacement session that hasn't answered yet at stop: once the end-of-audio frame has actually
    /// been sent, waits up to `grace` for a first server frame, then cancels (so `finish()` throws and the
    /// batch fallback takes over). A single send stuck for `stuckSend` (e.g. a hung handshake, so the end
    /// frame never goes out) also abandons it. Checked and cancelled together on the session queue.
    func abandonIfNoFirstFrame(grace: TimeInterval, stuckSend: TimeInterval = 8) {
        queue.async { [self] in
            checkFirstFrameGrace(grace: grace, stuckSend: stuckSend)
        }
    }

    private func checkFirstFrameGrace(grace: TimeInterval, stuckSend: TimeInterval) {
        guard !isClosed, !isServerFinished, !didReceiveServerFrame else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let afterEnd = endFrameSentAt.map { now - $0 } ?? 0
        let sendAge = sendStartedAt.map { now - $0 } ?? 0
        if afterEnd > grace || sendAge > stuckSend {
            onLog?("stream abandoned: no server frame after_end=\(String(format: "%.1f", afterEnd))s send_age=\(String(format: "%.1f", sendAge))s")
            cancelOnQueue()
            return
        }
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.checkFirstFrameGrace(grace: grace, stuckSend: stuckSend)
        }
    }

    /// Whether any server frame (that didn't fail the stream) has arrived.
    /// Safe from the main queue: the session queue never waits on the main queue.
    func hasReceivedServerFrame() -> Bool {
        queue.sync { didReceiveServerFrame }
    }

    enum StaleCheck {
        case healthy
        /// Cancelled; `reason` is a log category with numbers only, `recorded` the failure kept before it.
        case cancelled(reason: String, recorded: StreamingError?)
    }

    /// Atomically on the session queue: if the connection or the processing looks stuck, cancels the
    /// session and returns why (and any failure it had recorded, e.g. a 402); otherwise `.healthy`.
    /// - connection: a ping sent `connectionTimeout` ago is still unanswered, or one send (including
    ///   the config during the handshake) has been in flight that long;
    /// - processing: more than `processingBacklog` of sent audio is unprocessed and the processed
    ///   position hasn't moved for `processingTimeout`.
    /// Safe from the main queue: the session queue never waits on the main queue.
    func cancelIfStale(
        connectionTimeout: TimeInterval, processingBacklog: TimeInterval, processingTimeout: TimeInterval
    ) -> StaleCheck {
        queue.sync {
            guard !isClosed, !isFinishing else { return .healthy }
            let now = ProcessInfo.processInfo.systemUptime
            let pingAge = unansweredPings.values.min().map { now - $0 } ?? 0
            let sendAge = sendStartedAt.map { now - $0 } ?? 0
            let backlogSeconds = (Double(sentBytes) / 32 - processedMs) / 1000
            let processingIdle = now - processedAdvancedAt
            let reason: String
            if pingAge > connectionTimeout || sendAge > connectionTimeout {
                reason = "stalled ping_age=\(String(format: "%.1f", pingAge))s send_age=\(String(format: "%.1f", sendAge))s first_frame=\(didReceiveServerFrame)"
            } else if backlogSeconds > processingBacklog, processingIdle > processingTimeout {
                reason = "stalled_processing backlog=\(String(format: "%.1f", backlogSeconds))s idle=\(String(format: "%.1f", processingIdle))s"
            } else {
                return .healthy
            }
            let recorded = failure
            cancelOnQueue()
            return .cancelled(reason: reason, recorded: recorded)
        }
    }

    /// The id of an outgoing `{"type":"ping","id":N}` frame.
    private static func pingID(of text: String) -> Int? {
        guard text.hasPrefix(#"{"type":"ping","id":"#) else { return nil }
        return Int(text.dropFirst(#"{"type":"ping","id":"#.count).dropLast())
    }

    /// Installs `handler` (called on the session queue with the processed audio position in ms whenever
    /// it grows) and returns the current position and the audio appended so far (ms), atomically.
    /// Safe from the main queue: the session queue never waits on the main queue.
    func observeProgress(_ handler: @escaping (Double) -> Void) -> (processedMs: Double, appendedMs: Double) {
        queue.sync {
            progressHandler = handler
            return (processedMs, Double(appendedBytes) / 32)
        }
    }

    /// Cancels like `cancel()` and returns the failure recorded before it, atomically on the session queue,
    /// so a 402 handled concurrently is either returned here or not recorded at all.
    /// Safe from the main queue: the session queue never waits on the main queue.
    func cancelReturningFailure() -> StreamingError? {
        queue.sync {
            let recorded = failure
            cancelOnQueue()
            return recorded
        }
    }

    // MARK: - Private (queue-confined)

    private func cancelOnQueue() {
        failure = failure ?? .closed
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: StreamingError.closed)
        }
        close()
    }

    private func pumpSend() {
        guard !isSending, !isClosed, failure == nil, sendFailure == nil, let task, !outbox.isEmpty,
              let message = outbox.popFirst() else { return }
        isSending = true
        sendStartedAt = ProcessInfo.processInfo.systemUptime
        if case .data(let chunk) = message { inFlightAudioBytes = chunk.count }
        task.send(message) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.isSending = false
                self.sendStartedAt = nil
                self.inFlightAudioBytes = 0
                if let error {
                    var isFinishFrame = false
                    if case .string(let text) = message, text.isEmpty { isFinishFrame = true }
                    self.sendFailed(error, isFinishFrame: isFinishFrame)
                    return
                }
                if case .data(let sent) = message { self.sentBytes += sent.count }
                // A ping counts as outstanding from when it actually went out (not while it waited in line)
                // (unless its pong — or a later one — was already handled)
                if case .string(let text) = message, let id = Self.pingID(of: text), id > self.highestPongID {
                    self.unansweredPings[id] = ProcessInfo.processInfo.systemUptime
                }
                if case .string(let text) = message, text.isEmpty {
                    self.endFrameSentAt = ProcessInfo.processInfo.systemUptime
                }
                self.pumpSend()
            }
        }
    }

    private func receiveNext() {
        guard !isClosed, let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.isClosed else { return }
                switch result {
                case .success(let message):
                    self.lastServerFrameAt = ProcessInfo.processInfo.systemUptime
                    if !self.didLogFirstResponse {
                        self.didLogFirstResponse = true
                        self.onLog?("stream first response after=\(self.elapsedMilliseconds())ms")
                    }
                    if case .string(let text) = message {
                        self.handle(text: text)
                    }
                    // Only a frame that didn't fail the stream (an error frame answering the config doesn't
                    // count) shows the server is working on it
                    if !self.didReceiveServerFrame, self.failure == nil, !self.isClosed || self.isServerFinished {
                        self.didReceiveServerFrame = true
                        let callback = self.onFirstServerFrame
                        DispatchQueue.main.async { callback?() }
                    }
                    if !self.isServerFinished, self.failure == nil {
                        self.receiveNext()
                    }
                case .failure(let error):
                    self.failFromTransport(error)
                }
            }
        }
    }

    private func handle(text: String) {
        guard let data = text.data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if response["type"] as? String == "pong" {
            if let id = (response["id"] as? NSNumber)?.intValue {
                unansweredPings = unansweredPings.filter { $0.key > id }
                highestPongID = max(highestPongID, id)
            }
            return
        }

        // During the send-failure grace period only a 402 or 401/403 decides the outcome; other frames are ignored
        // (the grace timer or a receive failure reports the send error). If only the finish frame failed,
        // tokens and `finished` are still processed so the transcript succeeds.
        if sendFailure != nil, balanceExhaustedError(from: response) == nil, !isAuthErrorCode(response["error_code"]) {
            let isErrorFrame = response["error_code"] != nil || response["error_message"] != nil
            guard sendFailedOnFinishFrameOnly, !isErrorFrame else { return }
        }

        if response["error_code"] != nil || response["error_message"] != nil {
            let code = response["error_code"].map { "\($0)" } ?? "-"
            let message = response["error_message"] as? String ?? ""
            if let exhausted = balanceExhaustedError(from: response) {
                fail(exhausted)
            } else if isAuthErrorCode(response["error_code"]) {
                fail(.authRejected("code=\(code)"))
            } else {
                fail(.server("\(code) \(message)"))
            }
            return
        }

        var reportedMs = (response["total_audio_proc_ms"] as? NSNumber)?.doubleValue ?? 0
        if let tokens = response["tokens"] as? [[String: Any]] {
            for token in tokens {
                if let endMs = (token["end_ms"] as? NSNumber)?.doubleValue {
                    reportedMs = max(reportedMs, endMs)
                }
                guard let isFinal = token["is_final"] as? Bool, isFinal,
                      let tokenText = token["text"] as? String else { continue }
                // Skip special control tokens such as <fin> / <end>
                if tokenText.hasPrefix("<"), tokenText.hasSuffix(">") { continue }
                finalTokens.append(tokenText)
            }
        }
        if reportedMs > processedMs {
            processedMs = reportedMs
            processedAdvancedAt = ProcessInfo.processInfo.systemUptime
            progressHandler?(reportedMs)
        }

        if let isFinished = response["finished"] as? Bool, isFinished {
            isServerFinished = true
            onLog?("stream finished after=\(elapsedString()) sentBytes=\(sentBytes)")
            let result = finalTokens.joined()
            if let cont = continuation {
                continuation = nil
                cont.resume(returning: result)
            }
            close()
        }
    }

    /// Transport errors: an HTTP 402 on the handshake also means the balance is exhausted.
    /// After a send failure, any other transport error reports the original send error.
    private func failFromTransport(_ error: Error) {
        if isBalanceExhaustedResponse(task?.response) {
            fail(.balanceExhausted(errorType: nil, message: nil), underlying: error)
        } else if let status = authRejectedStatus(task?.response) {
            fail(.authRejected("http=\(status)"), underlying: error)
        } else if let sendFailure {
            failWithSendError(sendFailure)
        } else {
            fail(.connectionFailed(error.localizedDescription), underlying: error)
        }
    }

    private func failWithSendError(_ error: Error) {
        fail(.connectionFailed(error.localizedDescription), underlying: error)
    }

    /// A failed send stops sending. For a short grace period only a 402 error frame (the server may have
    /// sent one just before closing) or, if only the finish frame failed, a `finished` response decides
    /// the outcome; otherwise the end of the grace period or a receive failure reports the send error.
    private func sendFailed(_ error: Error, isFinishFrame: Bool) {
        if isBalanceExhaustedResponse(task?.response) {
            failFromTransport(error)
            return
        }
        guard sendFailure == nil else { return }
        sendFailure = error
        sendFailedOnFinishFrameOnly = isFinishFrame
        queue.asyncAfter(deadline: .now() + sendFailureGrace) { [weak self] in
            guard let self, self.failure == nil else { return }
            self.failWithSendError(error)
        }
    }

    private func fail(_ error: StreamingError, underlying: Error? = nil) {
        guard !isClosed, !isServerFinished else { return }
        let isFirstFailure = failure == nil
        if isFirstFailure {
            failure = error
            logFailure(error, underlying: underlying)
        }
        // Report immediately only while recording (before finish()); later failures surface via finish().
        let notify = isFirstFailure && !isFinishing && continuation == nil
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: failure ?? error)
            close()
        } else if case .timeout = error {
            close()
        }
        // Without a waiting continuation the error is kept and reported by finish().

        if notify {
            switch error {
            case .connectionFailed, .server, .balanceExhausted, .authRejected:
                let callback = onFailure
                DispatchQueue.main.async { callback?(error) }
            case .timeout, .closed:
                break
            }
        }
    }

    private func elapsedMilliseconds() -> Int {
        Int((startTime.map { Date().timeIntervalSince($0) } ?? 0) * 1000)
    }

    private func elapsedString() -> String {
        String(format: "%.1fs", startTime.map { Date().timeIntervalSince($0) } ?? 0)
    }

    private func logFailure(_ error: StreamingError, underlying: Error?) {
        let phase = isFinishing ? "finishing" : "recording"
        let detail: String
        if case .server(let message) = error {
            detail = "server \(message)"
        } else if case .balanceExhausted(let errorType, let message) = error {
            detail = "server 402 \(errorType ?? "-") \(message ?? "") (Soniox 잔액/한도 소진)"
        } else if case .authRejected(let detailText) = error {
            detail = "auth rejected \(detailText)"
        } else {
            let nsError = (underlying ?? error) as NSError
            detail = "\(nsError.domain) \(nsError.code) \(nsError.localizedDescription)"
        }
        onLog?("stream failed after=\(elapsedString()) sentBytes=\(sentBytes) phase=\(phase) error=\(detail)")
    }

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        outbox.removeAll()
        pendingAudio = Data()
        task?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()
        task = nil
        urlSession = nil
    }

    enum StreamingError: LocalizedError {
        case connectionFailed(String)
        case server(String)
        /// HTTP 402: balance exhausted or a monthly budget cap (told apart by `error_type`).
        case balanceExhausted(errorType: String?, message: String?)
        /// HTTP / error code 401 or 403: the API key was rejected (retrying won't help).
        case authRejected(String)
        case timeout
        case closed

        var errorDescription: String? {
            switch self {
            case .connectionFailed(let detail):
                return "음성 인식 서버 연결에 실패했습니다: \(detail)"
            case .server(let detail):
                return "음성 인식 서버 오류: \(detail)"
            case .balanceExhausted:
                if isMonthlyBudgetLimit {
                    return "Soniox 월간 사용 한도를 초과했습니다. console.soniox.com에서 한도를 올려 주세요."
                }
                if isBalanceLimitKindUnknown {
                    return "Soniox 잔액 또는 월간 한도가 소진되었습니다. console.soniox.com에서 확인해 주세요."
                }
                return "Soniox 잔액이 바닥났습니다. console.soniox.com에서 충전해 주세요."
            case .authRejected(let detail):
                return "Soniox 인증 오류(\(detail)): API 키를 확인해 주세요."
            case .timeout:
                return "음성 인식 응답 시간이 초과되었습니다."
            case .closed:
                return "음성 인식 세션이 종료되었습니다."
            }
        }

        /// True when a 402 means a monthly budget cap (`*_monthly_budget_exhausted`), not an empty balance.
        /// Falls back to the server message when `error_type` is missing.
        var isMonthlyBudgetLimit: Bool {
            guard case .balanceExhausted(let errorType, let message) = self else { return false }
            let text = (errorType ?? message ?? "").lowercased()
            return text.contains("monthly") || text.contains("budget")
        }

        /// True for a 402 without `error_type` or `error_message` (e.g. an HTTP 402 on the handshake):
        /// it can't be told whether the balance or a monthly budget ran out.
        var isBalanceLimitKindUnknown: Bool {
            guard case .balanceExhausted(let errorType, let message) = self else { return false }
            return (errorType ?? "").isEmpty && (message ?? "").isEmpty
        }

        /// Worth retrying later (Soniox: 503/5xx, 408 request_timeout, 429 limits — retry with backoff):
        /// network failures, timeouts and transient server codes. 400-type config errors, 401/403, 402
        /// and a cancelled session are final.
        var isTransient: Bool {
            switch self {
            case .connectionFailed, .timeout: return true
            case .server(let detail):
                guard let code = Int(detail.split(separator: " ").first ?? "") else { return false }
                return code == 408 || code == 429 || (500...599).contains(code)
            case .balanceExhausted, .authRejected, .closed: return false
            }
        }

        /// Server-provided `error_message` of a 402, if any.
        var serverMessage: String? {
            if case .balanceExhausted(_, let message) = self { return message }
            return nil
        }
    }
}

/// Set once when the batch transcription's overall deadline passes (read after the socket is cancelled).
private final class DeadlineFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock(); fired = true; lock.unlock()
    }

    var hasFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

/// Soniox requires the API key on the WebSocket handshake (Authorization header);
/// sending it only in the start message is refused from 2027-01-15.
private func authorizedRequest(url: URL, apiKey: String) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    return request
}

/// `error_code` arrives as a number or a string depending on the path. Only exactly 402 counts.
/// 401/403: the server rejected the API key.
private func isAuthErrorCode(_ code: Any?) -> Bool {
    switch code {
    case let number as NSNumber: return ["401", "403"].contains(number.stringValue)
    case let text as String: return ["401", "403"].contains(text)
    default: return false
    }
}

/// The handshake's HTTP status when it is 401/403.
private func authRejectedStatus(_ response: URLResponse?) -> Int? {
    guard let status = (response as? HTTPURLResponse)?.statusCode, status == 401 || status == 403 else { return nil }
    return status
}

/// FIFO of outgoing frames with O(1) dequeue (a head index; consumed slots are dropped in bulk).
private struct MessageQueue {
    /// Consumed slots are set to nil so their payloads are released right away.
    private var items: [URLSessionWebSocketTask.Message?] = []
    private var head = 0

    var isEmpty: Bool { head >= items.count }

    /// Audio bytes still queued.
    var audioBytes: Int {
        items[head...].reduce(0) { total, message in
            if case .data(let chunk)? = message { return total + chunk.count }
            return total
        }
    }

    mutating func append(_ message: URLSessionWebSocketTask.Message) {
        items.append(message)
    }

    mutating func popFirst() -> URLSessionWebSocketTask.Message? {
        guard head < items.count else { return nil }
        let message = items[head]
        items[head] = nil
        head += 1
        if head >= 256, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        return message
    }

    mutating func removeAll() {
        items.removeAll()
        head = 0
    }
}

private func isBalanceExhaustedCode(_ code: Any?) -> Bool {
    switch code {
    case let number as NSNumber: return number.stringValue == "402"
    case let text as String: return text == "402"
    default: return false
    }
}

/// Builds the 402 error (with `error_type` / `error_message`) from a server error frame, or nil if it isn't a 402.
private func balanceExhaustedError(from response: [String: Any]) -> SonioxStreamingSession.StreamingError? {
    guard isBalanceExhaustedCode(response["error_code"]) else { return nil }
    return .balanceExhausted(
        errorType: response["error_type"] as? String,
        message: response["error_message"] as? String
    )
}

private func isBalanceExhaustedResponse(_ response: URLResponse?) -> Bool {
    (response as? HTTPURLResponse)?.statusCode == 402
}
