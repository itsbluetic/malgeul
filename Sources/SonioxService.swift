import Foundation

final class SonioxService: NSObject, URLSessionWebSocketDelegate {
    private let url = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!

    func transcribe(audioData: Data, apiKey: String, language: String) async throws -> String {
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

        while !finished {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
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

                // After a failed audio send, other frames are ignored during the grace period; the outcome is
                // a 402 or, when the grace period ends or the receive fails, the send error
                if sendError != nil, !onlyFinishFrameFailed {
                    continue
                }

                // Any other error frame fails the batch transcription (tokens received so far are incomplete)
                if response["error_code"] != nil || response["error_message"] != nil {
                    let code = response["error_code"].map { "\($0)" } ?? "-"
                    let errorMessage = response["error_message"] as? String ?? ""
                    task.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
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

// MARK: - Streaming Session

/// Streams audio to Soniox while recording so the transcript is ready right after stop.
/// All mutable state is confined to `queue`; sends are issued one at a time to preserve order.
final class SonioxStreamingSession: @unchecked Sendable {
    private let url = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    private let chunkBytes = 3200 // ~100ms of 16kHz 16-bit mono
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

    // Queue-confined state
    private var urlSession: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pendingAudio = Data()
    private var outbox: [URLSessionWebSocketTask.Message] = []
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

    init(apiKey: String, language: String) {
        self.apiKey = apiKey
        self.language = language
    }

    /// Opens the WebSocket and queues the config message as the first message.
    func start() {
        queue.async { [self] in
            guard task == nil, !isClosed else { return }
            startTime = Date()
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
        }
    }

    /// Accepts converted PCM from the audio tap thread. Order is preserved by the serial queue.
    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [self] in
            guard !isClosed, !isFinishing else { return }
            pendingAudio.append(data)
            while pendingAudio.count >= chunkBytes {
                outbox.append(.data(pendingAudio.prefix(chunkBytes)))
                pendingAudio = Data(pendingAudio.dropFirst(chunkBytes))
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

                if !pendingAudio.isEmpty {
                    outbox.append(.data(pendingAudio))
                    pendingAudio = Data()
                }
                outbox.append(.string(""))
                pumpSend()

                queue.asyncAfter(deadline: .now() + finishTimeout) { [weak self] in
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
        guard !isSending, !isClosed, failure == nil, sendFailure == nil, let task, !outbox.isEmpty else { return }
        let message = outbox.removeFirst()
        isSending = true
        task.send(message) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.isSending = false
                if let error {
                    var isFinishFrame = false
                    if case .string(let text) = message, text.isEmpty { isFinishFrame = true }
                    self.sendFailed(error, isFinishFrame: isFinishFrame)
                    return
                }
                if case .data(let sent) = message { self.sentBytes += sent.count }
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
                    if !self.didLogFirstResponse {
                        self.didLogFirstResponse = true
                        self.onLog?("stream first response after=\(self.elapsedMilliseconds())ms")
                    }
                    if case .string(let text) = message {
                        self.handle(text: text)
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

        // During the send-failure grace period only a 402 decides the outcome; other frames are ignored
        // (the grace timer or a receive failure reports the send error). If only the finish frame failed,
        // tokens and `finished` are still processed so the transcript succeeds.
        if sendFailure != nil, balanceExhaustedError(from: response) == nil {
            let isErrorFrame = response["error_code"] != nil || response["error_message"] != nil
            guard sendFailedOnFinishFrameOnly, !isErrorFrame else { return }
        }

        if response["error_code"] != nil || response["error_message"] != nil {
            let code = response["error_code"].map { "\($0)" } ?? "-"
            let message = response["error_message"] as? String ?? ""
            if let exhausted = balanceExhaustedError(from: response) {
                fail(exhausted)
            } else {
                fail(.server("\(code) \(message)"))
            }
            return
        }

        if let tokens = response["tokens"] as? [[String: Any]] {
            for token in tokens {
                guard let isFinal = token["is_final"] as? Bool, isFinal,
                      let tokenText = token["text"] as? String else { continue }
                // Skip special control tokens such as <fin> / <end>
                if tokenText.hasPrefix("<"), tokenText.hasSuffix(">") { continue }
                finalTokens.append(tokenText)
            }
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
            case .connectionFailed, .server, .balanceExhausted:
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
