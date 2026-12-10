import Foundation

/// Streams audio to Gemini Live (`gemini-3.5-transcribe-live`) while recording.
///
/// Protocol (Live API, BidiGenerateContent): a `setup` message first, audio only after `setupComplete`
/// (earlier audio is buffered), `realtimeInput.audio` chunks of 16kHz mono s16le, then
/// `realtimeInput.audioStreamEnd`. Finalized text arrives as `serverContent.inputTranscription.text`
/// once per turn (server VAD splits turns at pauses); `interimInputTranscription` is ignored.
///
/// Completion: no explicit "finished" signal exists, and Google doesn't guarantee the order of
/// `inputTranscription` relative to other server messages. Measured: after `audioStreamEnd` the last
/// turn's `inputTranscription` arrives followed by `serverContent.generationComplete` (0.3–0.4s), then
/// `voiceActivity ACTIVITY_END`; no `turnComplete`.
/// A turn is "open" from speech evidence (`ACTIVITY_START` or non-empty interim text) until finalized
/// text arrives. After the end signal a settle timer restarts on every message:
/// - no open turn and a completion flag (`generationComplete`/`turnComplete`) seen since the last
///   finalized text, or while that text's turn was open → `completionGrace` (late pieces still get in),
/// Only transcription/activity/completion messages restart it; whitespace-only text doesn't finalize a
/// turn; a normal socket close with finalized text and no open turn after the end signal is a success.
/// - no open turn otherwise → `idleAfterEnd`,
/// - open turn → `idleAfterEndOpenTurn`, and expiring with the turn still open is a failure
///   (speech without its final text), so the Soniox batch fallback re-transcribes the whole recording.
/// `finishTimeout` bounds everything.
///
/// Failures never abort the recording. A failure while recording is reported once through `onFailure`
/// (main queue) so the controller can switch the recording to a new Soniox streaming session that gets
/// the whole recording replayed; the failure is also kept and thrown from `finish()`. A failure after
/// `finish()` starts makes the controller fall back to the Soniox batch transcription (with progress).
/// As a shadow session (Soniox is the primary engine and `gemini_shadow_until` is in the future) it gets
/// the same audio, but its result or failure is only logged: no fallback, UI or effect on the transcript.
/// A shadow session (`isShadow`) logs failures as a category only (never server message text, which may
/// echo transcript or keys) and fails with `.backlog` instead of buffering more than ~30s of unsent audio.
/// All mutable state is confined to `queue`; sends are issued one at a time to preserve order.
final class GeminiLiveSession: @unchecked Sendable, TranscriptionStreamingSession {
    static let model = "gemini-3.5-transcribe-live"
    /// google.rpc status names allowed into failure categories; any other server string is dropped.
    private static let knownRPCStatuses: Set<String> = [
        "INVALID_ARGUMENT", "RESOURCE_EXHAUSTED", "UNAVAILABLE", "DEADLINE_EXCEEDED", "PERMISSION_DENIED",
        "UNAUTHENTICATED", "INTERNAL", "CANCELLED", "FAILED_PRECONDITION", "ABORTED", "NOT_FOUND"
    ]
    private let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    private let chunkBytes = 3200 // ~100ms of 16kHz 16-bit mono
    private let finishTimeout: TimeInterval = 15
    /// Wait after a completion flag (no open turn) for final pieces that arrive out of order.
    private let completionGrace: TimeInterval = 0.3
    /// Silence after the end signal that counts as done when no turn is open.
    private let idleAfterEnd: TimeInterval = 1.0
    /// Silence after the end signal while a turn is open; expiring then is a failure (fallback).
    private let idleAfterEndOpenTurn: TimeInterval = 3.0

    private let apiKey: String
    private let language: String
    private let isShadow: Bool
    /// Shadow only: unsent audio (~30s of 16kHz s16le) beyond which the session fails with `.backlog`.
    private let maxShadowBacklogBytes = 960_000
    private let queue = DispatchQueue(label: "com.anmen.malgeul.gemini-stream")

    /// Called once on the main queue for a failure before `finish()` (never for a shadow session).
    /// Set before `start()`.
    var onFailure: ((Error) -> Void)?
    var onLog: ((String) -> Void)?

    // Queue-confined state
    private var urlSession: URLSession?
    private var task: URLSessionWebSocketTask?
    private var isSetupComplete = false
    private var pendingAudio = Data()
    /// Pending frames; `pcmBytes` is 0 only for the end signal.
    private var outbox: [(text: String, pcmBytes: Int)] = []
    private var isSending = false
    private var isFinishing = false
    private var endSignalSent = false
    private var isClosed = false
    private var isDone = false
    /// Speech evidence (ACTIVITY_START or non-empty interim text) seen since the last finalized text.
    private var isTurnOpen = false
    /// A completion flag arrived after the last finalized text (kept even before the end signal is sent).
    private var completionSinceLastFinal = false
    /// A completion flag arrived while a turn was open; it carries over to that turn's finalized text
    /// (the flag may precede the text), so completion then uses the short grace.
    private var completionWhileTurnOpen = false
    /// A turn boundary event (ACTIVITY_START/END or a completion flag) since the last finalized text:
    /// the next finalized text is separated by a space.
    private var boundarySinceLastFinal = false
    private var transcript = ""
    private var failure: GeminiLiveError?
    /// "recording" or "finishing": when `fail(_:)` recorded the failure (nil if cancelled or no failure).
    private var failurePhase: String?
    /// Failure category without server message text, e.g. "connection http=429 close=1008" (see `fail`).
    private var failureCategory: String?
    private var continuation: CheckedContinuation<String, Error>?
    private var startTime: Date?
    private var finishTime: Date?
    private var sentBytes = 0
    private var didLogFirstResponse = false
    private var idleToken = 0

    init(apiKey: String, language: String, isShadow: Bool = false) {
        self.apiKey = apiKey
        self.language = language
        self.isShadow = isShadow
    }

    func start() {
        queue.async { [self] in
            guard task == nil, !isClosed else { return }
            startTime = Date()
            log("gemini stream start model=\(Self.model)")

            let languageCode = language == "en" ? "en-US" : "ko-KR"
            let setup: [String: Any] = [
                "setup": [
                    "model": "models/\(Self.model)",
                    "generationConfig": ["responseModalities": ["TEXT"]],
                    "inputAudioTranscription": ["languageCodes": [languageCode]]
                ]
            ]
            guard let setupData = try? JSONSerialization.data(withJSONObject: setup),
                  let setupString = String(data: setupData, encoding: .utf8) else {
                fail(.connectionFailed("설정 메시지를 만들 수 없습니다."))
                return
            }

            // The key goes in a header, never in the URL (URLs end up in logs)
            var request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            let session = URLSession(configuration: .default)
            let webSocketTask = session.webSocketTask(with: request)
            webSocketTask.maximumMessageSize = 16 * 1024 * 1024
            urlSession = session
            task = webSocketTask
            webSocketTask.resume()

            // The setup message goes out first; audio waits in the outbox until `setupComplete`
            isSending = true
            webSocketTask.send(.string(setupString)) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    self.isSending = false
                    if let error {
                        self.failFromTransport(error)
                        return
                    }
                    self.pumpSend()
                }
            }
            receiveNext()
        }
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [self] in
            guard !isClosed, !isFinishing, failure == nil else { return }
            pendingAudio.append(data)
            while pendingAudio.count >= chunkBytes {
                outbox.append((audioMessage(pendingAudio.prefix(chunkBytes)), chunkBytes))
                pendingAudio = Data(pendingAudio.dropFirst(chunkBytes))
            }
            // A stalled shadow (e.g. no setupComplete) must not grow memory for the whole recording
            if isShadow, pendingAudio.count + outbox.reduce(0, { $0 + $1.pcmBytes }) > maxShadowBacklogBytes {
                fail(.backlog)
                return
            }
            pumpSend()
        }
    }

    func finish() async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                if let failure {
                    close()
                    cont.resume(throwing: failure)
                    return
                }
                guard !isClosed, !isFinishing else {
                    cont.resume(throwing: GeminiLiveError.closed)
                    return
                }
                isFinishing = true
                finishTime = Date()
                continuation = cont

                if !pendingAudio.isEmpty {
                    outbox.append((audioMessage(pendingAudio), pendingAudio.count))
                    pendingAudio = Data()
                }
                outbox.append((#"{"realtimeInput":{"audioStreamEnd":true}}"#, 0))
                pumpSend()

                queue.asyncAfter(deadline: .now() + finishTimeout) { [weak self] in
                    self?.fail(.timeout)
                }
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelOnQueue()
        }
    }

    func cancelReturningRecordedFailure() -> Error? {
        queue.sync {
            let recorded = failure
            cancelOnQueue()
            return recorded
        }
    }

    /// Phase ("recording"/"finishing") and category of the recorded failure, for the shadow summary line.
    /// Neither contains server message text. Call off the session queue (e.g. after `finish()` returned).
    func recordedFailureSummary() -> (phase: String?, category: String?) {
        queue.sync { (failurePhase, failureCategory) }
    }

    // MARK: - Private (queue-confined)

    private func audioMessage(_ pcm: Data) -> String {
        // Base64 has no characters that need JSON escaping
        #"{"realtimeInput":{"audio":{"data":""# + pcm.base64EncodedString()
            + #"","mimeType":"audio/pcm;rate=16000"}}}"#
    }

    private func cancelOnQueue() {
        failure = failure ?? .closed
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: GeminiLiveError.closed)
        }
        close()
    }

    private func pumpSend() {
        guard isSetupComplete, !isSending, !isClosed, failure == nil, let task, !outbox.isEmpty else { return }
        let (message, pcmBytes) = outbox.removeFirst()
        isSending = true
        task.send(.string(message)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.isSending = false
                if let error {
                    self.failFromTransport(error)
                    return
                }
                if pcmBytes == 0 {
                    self.endSignalSent = true
                    self.log("gemini end signal sent sentBytes=\(self.sentBytes) after=\(self.elapsedSinceFinish())")
                    // Re-evaluates what already arrived (a completion flag may precede this callback)
                    self.armSettleTimer()
                } else {
                    self.sentBytes += pcmBytes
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
                    let data: Data?
                    switch message {
                    case .string(let text): data = text.data(using: .utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: data = nil
                    }
                    if let data { self.handle(data) }
                    if !self.isClosed { self.receiveNext() }
                case .failure(let error):
                    self.failFromTransport(error)
                }
            }
        }
    }

    private func handle(_ data: Data) {
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if response["setupComplete"] != nil {
            isSetupComplete = true
            log("gemini setup complete after=\(elapsedMilliseconds())ms")
            pumpSend()
            return
        }

        if let error = response["error"] {
            let detail = describe(error)
            // Category-safe parts only: numeric code and a status from the fixed google.rpc list
            var safeParts: [String] = []
            if let object = error as? [String: Any] {
                // Only HTTP-range codes: an arbitrary integer could echo transcript content (e.g. a phone number)
                if let code = object["code"] as? Int, (100...599).contains(code) { safeParts.append("code=\(code)") }
                if let status = object["status"] as? String, Self.knownRPCStatuses.contains(status) {
                    safeParts.append("status=\(status)")
                }
            }
            fail(isQuotaError(detail) ? .quotaExceeded(detail) : .server(detail),
                 safeDetail: safeParts.isEmpty ? nil : safeParts.joined(separator: " "))
            return
        }

        if let goAway = response["goAway"] as? [String: Any] {
            // `timeLeft` is server text: a shadow logs the event only
            log(isShadow ? "gemini goAway" : "gemini goAway timeLeft=\(goAway["timeLeft"].map { "\($0)" } ?? "-")")
        }

        if !didLogFirstResponse, response["serverContent"] != nil {
            didLogFirstResponse = true
            log("gemini first response after=\(elapsedMilliseconds())ms")
        }

        // Only transcription, activity and completion messages restart the settle timer; unrelated
        // frames (usageMetadata, goAway, …) must not push completion out to the hard timeout.
        var isTranscriptionEvent = false

        if let activity = response["voiceActivity"] as? [String: Any], let type = activity["type"] as? String {
            // Both ends of a speech segment mark a turn boundary; only the start opens a turn.
            // ACTIVITY_END doesn't close it: the turn closes when its finalized text arrives.
            isTranscriptionEvent = true
            boundarySinceLastFinal = true
            if type == "ACTIVITY_START" { isTurnOpen = true }
        }

        if let content = response["serverContent"] as? [String: Any] {
            if let interim = content["interimInputTranscription"] as? [String: Any],
               let text = interim["text"] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Whitespace-only interim frames neither open a turn nor push the settle timer back
                isTranscriptionEvent = true
                isTurnOpen = true
            }
            if let input = content["inputTranscription"] as? [String: Any],
               let text = input["text"] as? String {
                isTranscriptionEvent = true
                // Whitespace-only text isn't a finalized transcript: the turn stays open
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    appendFinal(text)
                    completionSinceLastFinal = isTurnOpen && completionWhileTurnOpen
                    completionWhileTurnOpen = false
                    isTurnOpen = false
                }
            }
            // A completion flag never closes an open turn: it may belong to an earlier turn, or arrive
            // before this turn's final text (then it counts once that text arrives).
            if (content["generationComplete"] as? Bool) == true || (content["turnComplete"] as? Bool) == true {
                isTranscriptionEvent = true
                completionSinceLastFinal = true
                boundarySinceLastFinal = true
                if isTurnOpen { completionWhileTurnOpen = true }
            }
        }

        if isTranscriptionEvent {
            armSettleTimer()
        }
    }

    /// Joins finalized text. A space separates pieces when a turn boundary event came in between, or
    /// when the previous piece ends a sentence; never when either side already has whitespace.
    private func appendFinal(_ text: String) {
        if let last = transcript.last, !last.isWhitespace, let first = text.first, !first.isWhitespace,
           boundarySinceLastFinal || ".?!。".contains(last) {
            transcript.append(" ")
        }
        boundarySinceLastFinal = false
        transcript.append(text)
    }

    /// After the end signal, (re)starts the timer that decides completion from the current state.
    private func armSettleTimer() {
        guard endSignalSent, !isDone, !isClosed else { return }
        idleToken += 1
        let token = idleToken
        let delay: TimeInterval
        if isTurnOpen {
            delay = idleAfterEndOpenTurn
        } else if completionSinceLastFinal {
            delay = completionGrace
        } else {
            delay = idleAfterEnd
        }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.idleToken, !self.isDone, !self.isClosed else { return }
            if self.isTurnOpen {
                self.fail(.incomplete)
            } else {
                self.complete(reason: self.completionSinceLastFinal ? "generationComplete" : "idle")
            }
        }
    }

    private func complete(reason: String) {
        guard !isDone, failure == nil else { return }
        isDone = true
        log("gemini stream finished reason=\(reason) after=\(elapsedSinceFinish()) total=\(elapsedString()) sentBytes=\(sentBytes) chars=\(transcript.count)")
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: transcript)
        }
        close()
    }

    /// Transport errors: the handshake HTTP status (e.g. 429) and the close code/reason say why.
    private func failFromTransport(_ error: Error) {
        guard !isClosed, !isDone else { return }
        // A normal close after the end signal, with no open turn and finalized text in hand (e.g. during
        // the completion grace), ends the session successfully instead of discarding the transcript.
        if endSignalSent, failure == nil, !isTurnOpen,
           !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let task, task.closeCode == .normalClosure {  // goingAway (1001) may cut off a later turn: fall back
            complete(reason: "closed(\(task.closeCode.rawValue))")
            return
        }
        var parts: [String] = []
        if let status = (task?.response as? HTTPURLResponse)?.statusCode {
            parts.append("http=\(status)")
        }
        if let task, task.closeCode != .invalid {
            parts.append("close=\(task.closeCode.rawValue)")
            if let reason = task.closeReason, let text = String(data: reason, encoding: .utf8), !text.isEmpty {
                // Redact before truncating, so a key cut at the boundary can't leak its prefix
                parts.append("reason=\(String(redactAPIKeys(text, keys: [apiKey]).prefix(300)))")
            }
        }
        let nsError = error as NSError
        parts.append("\(nsError.domain) \(nsError.code) \(nsError.localizedDescription)")
        let detail = redactAPIKeys(parts.joined(separator: " "), keys: [apiKey])
        let status = (task?.response as? HTTPURLResponse)?.statusCode
        // Numbers and the error domain only (no close reason or description text)
        var safeParts: [String] = []
        if let status { safeParts.append("http=\(status)") }
        if let task, task.closeCode != .invalid { safeParts.append("close=\(task.closeCode.rawValue)") }
        safeParts.append("nserror=\(nsError.domain)/\(nsError.code)")
        let safeDetail = safeParts.joined(separator: " ")
        if status == 429 || isQuotaError(detail) {
            fail(.quotaExceeded(detail), safeDetail: safeDetail)
        } else {
            fail(.connectionFailed(detail), safeDetail: safeDetail)
        }
    }

    /// `safeDetail`: numbers/identifiers without server message text, appended to the category.
    private func fail(_ error: GeminiLiveError, safeDetail: String? = nil) {
        guard !isClosed, !isDone, failure == nil else { return }
        failure = error
        let phase = isFinishing ? "finishing" : "recording"
        failurePhase = phase
        let category = [error.category, safeDetail].compactMap { $0 }.joined(separator: " ")
        failureCategory = category
        // A shadow logs the category only: server message text may echo transcript or escaped keys
        let errorText = isShadow ? category : error.logDetail
        var line = "gemini stream failed after=\(elapsedString()) sentBytes=\(sentBytes) phase=\(phase) error=\(errorText)"
        if case .quotaExceeded = error {
            line += " (Gemini 할당량/결제 한도 — aistudio.google.com에서 확인)"
        }
        log(line)
        // While recording, the controller switches to Soniox right away; the failure is still kept for finish()
        if !isFinishing, continuation == nil, !isShadow {
            let callback = onFailure
            DispatchQueue.main.async { callback?(error) }
        }
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: error)
        }
        close()
    }

    /// Text of a server `error` value (object, string, null, …) with the API key removed.
    /// Only JSON containers go through JSONSerialization: a bare string or null raises an ObjC exception.
    private func describe(_ value: Any) -> String {
        let text: String
        if let string = value as? String {
            text = string
        } else if (value is [String: Any] || value is [Any]), JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value),
                  let json = String(data: data, encoding: .utf8) {
            text = json
        } else {
            text = "\(value)"
        }
        // Redact before truncating, so a key cut at the boundary can't leak its prefix
        return String(redactAPIKeys(text, keys: [apiKey]).prefix(300))
    }

    /// Log lines never carry the API key, whatever the server echoed back.
    private func log(_ line: String) {
        onLog?(redactAPIKeys(line, keys: [apiKey]))
    }

    private func isQuotaError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("resource_exhausted") || lower.contains("quota")
            || lower.contains("billing") || lower.contains("429")
    }

    private func elapsedMilliseconds() -> Int {
        Int((startTime.map { Date().timeIntervalSince($0) } ?? 0) * 1000)
    }

    private func elapsedString() -> String {
        String(format: "%.1fs", startTime.map { Date().timeIntervalSince($0) } ?? 0)
    }

    private func elapsedSinceFinish() -> String {
        "\(Int((finishTime.map { Date().timeIntervalSince($0) } ?? 0) * 1000))ms"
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

    enum GeminiLiveError: LocalizedError {
        case connectionFailed(String)
        case server(String)
        /// HTTP 429 / RESOURCE_EXHAUSTED / quota or billing errors.
        case quotaExceeded(String)
        /// Speech was detected but its final text never arrived.
        case incomplete
        case timeout
        case closed
        /// Shadow only: too much unsent audio buffered (the connection stalled).
        case backlog

        var errorDescription: String? {
            switch self {
            case .connectionFailed(let detail): return "Gemini 연결에 실패했습니다: \(detail)"
            case .server(let detail): return "Gemini 서버 오류: \(detail)"
            case .quotaExceeded(let detail): return "Gemini 할당량 또는 결제 한도를 초과했습니다: \(detail)"
            case .incomplete: return "Gemini가 마지막 발화의 확정 전사를 보내지 않았습니다."
            case .timeout: return "Gemini 응답 시간이 초과되었습니다."
            case .closed: return "Gemini 세션이 종료되었습니다."
            case .backlog: return "Gemini로 보내지 못한 오디오가 너무 많이 쌓였습니다."
            }
        }

        var logDetail: String {
            switch self {
            case .connectionFailed(let detail): return "connection \(detail)"
            case .server(let detail): return "server \(detail)"
            case .quotaExceeded(let detail): return "quota \(detail)"
            case .incomplete: return "incomplete (speech without final transcription)"
            case .timeout: return "timeout"
            case .closed: return "closed"
            case .backlog: return "backlog"
            }
        }

        /// Fixed category without any server text (shadow logging).
        var category: String {
            switch self {
            case .connectionFailed: return "connection"
            case .server: return "server"
            case .quotaExceeded: return "quota"
            case .incomplete: return "incomplete"
            case .timeout: return "timeout"
            case .closed: return "closed"
            case .backlog: return "backlog"
            }
        }
    }
}
