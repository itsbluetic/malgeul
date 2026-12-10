import Foundation

/// Real-time transcription engine chosen in the settings menu (`stt_engine` in config.json).
enum STTEngine: String, CaseIterable {
    case gemini
    case soniox

    var displayName: String {
        switch self {
        case .gemini: return "Gemini"
        case .soniox: return "Soniox"
        }
    }
}

/// One recording's streaming transcription, independent of the engine.
/// `StatusBarController` drives it: `start()` → `append(_:)` while recording → `finish()` or `cancel()`.
/// If streaming fails, the controller transcribes the recorded audio with the Soniox batch fallback.
protocol TranscriptionStreamingSession: AnyObject {
    /// Called on the main queue when the session wants the recording aborted (Soniox only; Gemini keeps recording).
    var onFailure: ((Error) -> Void)? { get set }
    /// Diagnostic log lines. Must never contain API keys.
    var onLog: ((String) -> Void)? { get set }
    func start()
    func append(_ data: Data)
    func finish() async throws -> String
    func cancel()
    /// Cancels and returns the failure recorded before it (used to surface a Soniox 402 on an empty recording).
    func cancelReturningRecordedFailure() -> Error?
}

extension SonioxStreamingSession: TranscriptionStreamingSession {
    func cancelReturningRecordedFailure() -> Error? {
        cancelReturningFailure()
    }
}

/// Replaces every API key in `text` with `<KEY>`. The single redaction point for log lines and
/// notification bodies: servers may echo a key back in error messages or close reasons.
/// Keys shorter than 8 characters are ignored so ordinary words are never redacted.
func redactAPIKeys(_ text: String, keys: [String]) -> String {
    var result = text
    for key in keys {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { continue }
        result = result.replacingOccurrences(of: trimmed, with: "<KEY>")
    }
    return result
}
