import AppKit
import UserNotifications
import Combine

final class StatusBarController: NSObject {
    private var statusItem: NSStatusItem!
    private let audioRecorder = AudioRecorder()
    private let sonioxService = SonioxService()
    private let hotkeyManager = HotkeyManager()
    private let configManager = ConfigManager.shared
    private let soundManager = SoundManager.shared

    private var streamingSession: TranscriptionStreamingSession?
    /// Engine of the current recording (the setting may change while recording).
    private var recordingEngine: STTEngine = .gemini
    /// Language of the current recording (⌥L while recording must not change this recording's fallback).
    private var recordingLanguage = "ko"
    /// All log writes go through this serial queue so lines never interleave or overwrite each other.
    private let logQueue = DispatchQueue(label: "com.anmen.malgeul.log")
    /// API keys to redact from log lines; confined to `logQueue`.
    private var logRedactionKeys: [String] = []
    private var transcriptionHistory: [String] = []
    private var cancellables = Set<AnyCancellable>()
    /// Soniox balance ran out; keeps 💸 in the menu bar until the next recording starts.
    private var balanceExhausted = false
    /// The last 402 shown; picks the menu item wording (top up vs. monthly limit vs. unknown).
    private var lastBalanceError: SonioxStreamingSession.StreamingError?
    /// Bumped on every recording start; late transcription results from older recordings must not touch the icon.
    private var recordingGeneration = 0
    /// Gemini Live session streamed alongside a Soniox recording only to measure Gemini (`gemini_shadow_until`).
    /// It never touches the transcript, icon, sounds or notifications; its outcome is only logged.
    private var shadowSession: GeminiLiveSession?
    /// Menu bar animation while the Soniox batch fallback runs (nil when none is shown).
    private var fallbackProgress: FallbackProgress?
    /// Batch fallback duration / audio duration. Measured 2026-12-10: 64s of audio → 56s, 9s → 6s.
    private let fallbackSpeedRatio = 0.9
    /// Next reconnect attempt or the connect watchdog of the current recording (main-confined).
    private var reconnectWork: DispatchWorkItem?
    /// Attempts in the current outage (0 while the primary session is healthy).
    private var reconnectAttempt = 0
    /// Uptime when the current outage began (nil while the primary session is healthy).
    private var outageStartedAt: TimeInterval?
    /// While recording, a Soniox primary whose ping has gone unanswered this long after it was sent, or
    /// whose current send has been stuck this long, is treated as failed (`stalled`) and replaced.
    private let stallTimeout: TimeInterval = 8
    /// Checks the primary session's liveness while recording (main run loop).
    private var livenessTimer: Timer?
    /// Reconnecting stopped for this recording (the key was rejected); audio keeps recording for the WAV.
    private var reconnectBlocked = false
    /// Generation whose saved recording is waiting for the network between retries (📡).
    private var pendingWaitGeneration: Int?
    /// Identifies one progress animation; callbacks of an older one are ignored.
    private var progressTokenCounter = 0
    /// Stalled processing: this much sent audio unprocessed while the processed position stands still
    /// for `processingStallTimeout` (pongs alone don't prove transcription is progressing).
    private let processingStallBacklog: TimeInterval = 10
    private let processingStallTimeout: TimeInterval = 10
    /// After stop, how long a replacement that never answered gets to produce its first frame.
    private let replacementStartGrace: TimeInterval = 3
    /// A normal result's ⌘V is scheduled and hasn't run yet; the clipboard must keep that text.
    private var pastesInFlight = 0
    /// How long the clipboard stays a pasted text after its ⌘V was posted (the target app may read it late).
    private let pasteSettle: TimeInterval = 1.0
    /// A saved recording's transcript waiting for the clipboard (a recording or a paste owned it).
    private var deferredClipboardTexts: [String] = []
    /// Delay before reconnect attempt N (1-based); the last value repeats.
    private let reconnectDelays: [TimeInterval] = [0, 0.5, 1, 2]
    /// Offline recordings: retry interval and how long to keep retrying after the first failure.
    private let pendingRetryInterval: TimeInterval = 10
    private let pendingRetryLimit: TimeInterval = 15 * 60

    private final class FallbackProgress {
        let generation: Int
        let token: Int
        let audioSeconds: Double
        /// 0...1, from `SonioxService.transcribe(onProgress:)`.
        var progress = 0.0
        /// When `progress` last changed (monotonic uptime); the remaining-time estimate counts down from here.
        var progressAt = ProcessInfo.processInfo.systemUptime
        var frame = 0
        var timer: Timer?

        init(generation: Int, token: Int, audioSeconds: Double, progress: Double) {
            self.generation = generation
            self.token = token
            self.audioSeconds = audioSeconds
            self.progress = progress
        }
    }

    /// Outcome of a shadow Gemini session, logged once the primary result is known.
    private struct ShadowOutcome {
        let elapsedMs: Int
        /// Character count of the trimmed transcript (nil on failure). The text itself is never logged.
        let chars: Int?
        /// `phase=... error=...` on failure.
        let failureDetail: String?
    }

    private let langBadge: [String: String] = ["ko": "KR", "en": "EN"]
    private let langNames: [String: String] = ["ko": "한국어", "en": "English"]

    override init() {
        super.init()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusTitle()

        refreshRedactionKeys()
        if let saveError = configManager.lastSaveError {
            log("config save failed at launch: \(saveError)")
        }

        requestNotificationPermission()
        setupHotkeys()
        buildMenu()

        // Observe recording state
        audioRecorder.$isRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.buildMenu()
            }
            .store(in: &cancellables)
    }

    // MARK: - Status Title

    /// The resting icon for the current state: recording (🔴, 🔴↻ while reconnecting), a saved recording
    /// waiting for the network (📡), or idle (🎤 / 💸).
    private func updateStatusTitle() {
        let emoji: String
        if audioRecorder.isRecording {
            emoji = outageStartedAt != nil || reconnectBlocked ? "🔴↻" : "🔴"
        } else if pendingWaitGeneration == recordingGeneration {
            emoji = "📡"
        } else {
            emoji = balanceExhausted ? "💸" : "🎤"
        }
        let badge = langBadge[configManager.config.language] ?? configManager.config.language.uppercased()
        statusItem.button?.title = "\(emoji)\(badge)"
    }

    private func setStatusTitle(_ emoji: String) {
        let badge = langBadge[configManager.config.language] ?? configManager.config.language.uppercased()
        statusItem.button?.title = "\(emoji)\(badge)"
    }

    // MARK: - Menu

    private func buildMenu() {
        let menu = NSMenu()

        let config = configManager.config
        let isRecording = audioRecorder.isRecording

        // Record toggle
        let recordTitle = isRecording ? "🔴 녹음 중지" : "🎤 녹음 시작"
        let hotkeyLabel = formatHotkey(config.recordHotkey)
        let recordItem = NSMenuItem(
            title: "\(recordTitle)       \(hotkeyLabel)",
            action: #selector(toggleRecording),
            keyEquivalent: ""
        )
        recordItem.target = self
        menu.addItem(recordItem)

        if balanceExhausted {
            let topUpTitle: String
            if lastBalanceError?.isMonthlyBudgetLimit == true {
                topUpTitle = "💸 Soniox 사용 한도 확인하기…"
            } else if lastBalanceError?.isBalanceLimitKindUnknown ?? true {
                topUpTitle = "💸 Soniox 잔액·한도 확인 필요 — console.soniox.com"
            } else {
                topUpTitle = "💸 Soniox 잔액 충전하기…"
            }
            let topUpItem = NSMenuItem(
                title: topUpTitle,
                action: #selector(openSonioxConsole),
                keyEquivalent: ""
            )
            topUpItem.target = self
            menu.addItem(topUpItem)
        }

        menu.addItem(.separator())

        // Language display
        let langName = langNames[config.language] ?? config.language
        let langHotkeyLabel = formatHotkey(config.langHotkey)
        let langItem = NSMenuItem(
            title: "전사 언어: \(langName)   \(langHotkeyLabel)",
            action: #selector(cycleLanguage),
            keyEquivalent: ""
        )
        langItem.target = self
        menu.addItem(langItem)

        // Auto paste toggle
        let autoPasteItem = NSMenuItem(
            title: "\(config.autoPaste ? "✓" : "  ") 자동 붙여넣기",
            action: #selector(toggleAutoPaste),
            keyEquivalent: ""
        )
        autoPasteItem.target = self
        menu.addItem(autoPasteItem)

        menu.addItem(.separator())

        // History submenu
        let historyItem = NSMenuItem(title: "최근 전사", action: nil, keyEquivalent: "")
        let historyMenu = NSMenu()
        if transcriptionHistory.isEmpty {
            let emptyItem = NSMenuItem(title: "(비어있음)", action: nil, keyEquivalent: "")
            historyMenu.addItem(emptyItem)
        } else {
            for (index, text) in transcriptionHistory.enumerated() {
                let display = text.count > 30 ? String(text.prefix(30)) + "..." : text
                let item = NSMenuItem(
                    title: display,
                    action: #selector(copyHistoryItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = index
                historyMenu.addItem(item)
            }
        }
        historyItem.submenu = historyMenu
        menu.addItem(historyItem)

        menu.addItem(.separator())

        // Settings submenu
        let settingsItem = NSMenuItem(title: "환경설정", action: nil, keyEquivalent: "")
        let settingsMenu = NSMenu()

        // Hotkey settings
        let hotkeyItem = NSMenuItem(title: "녹음 단축키 설정", action: nil, keyEquivalent: "")
        let hotkeyMenu = NSMenu()
        let hotkeys: [(String, String)] = [
            ("ctrl+alt", "⌃⌥"), ("alt+s", "⌥S"), ("alt+r", "⌥R"), ("alt+m", "⌥M"),
            ("ctrl+s", "⌃S"), ("ctrl+r", "⌃R"),
        ]
        for (key, label) in hotkeys {
            let check = config.recordHotkey == key ? "✓ " : "   "
            let item = NSMenuItem(
                title: "\(check)\(label)",
                action: #selector(setRecordHotkey(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = key
            hotkeyMenu.addItem(item)
        }
        hotkeyItem.submenu = hotkeyMenu
        settingsMenu.addItem(hotkeyItem)

        // Language settings
        let langSettingItem = NSMenuItem(title: "전사 언어", action: nil, keyEquivalent: "")
        let langMenu = NSMenu()
        let languages: [(String, String)] = [("ko", "한국어"), ("en", "English")]
        for (code, name) in languages {
            let check = config.language == code ? "✓ " : "   "
            let item = NSMenuItem(
                title: "\(check)\(name)",
                action: #selector(setLanguage(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = code
            langMenu.addItem(item)
        }
        langSettingItem.submenu = langMenu
        settingsMenu.addItem(langSettingItem)

        // Transcription engine
        let currentEngine = configManager.engine
        let engineItem = NSMenuItem(title: "전사 엔진: \(currentEngine.displayName)", action: nil, keyEquivalent: "")
        let engineMenu = NSMenu()
        for engine in STTEngine.allCases {
            let check = currentEngine == engine ? "✓ " : "   "
            let item = NSMenuItem(
                title: "\(check)\(engine.displayName)",
                action: #selector(setEngine(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = engine.rawValue
            engineMenu.addItem(item)
        }
        engineItem.submenu = engineMenu
        settingsMenu.addItem(engineItem)

        // Sound feedback
        let soundItem = NSMenuItem(
            title: "사운드 피드백 [\(config.soundFeedback ? "✓" : " ")]",
            action: #selector(toggleSoundFeedback),
            keyEquivalent: ""
        )
        soundItem.target = self
        settingsMenu.addItem(soundItem)

        settingsItem.submenu = settingsMenu
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: "Malgeul 종료",
            action: #selector(quitApp),
            keyEquivalent: ""
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - Hotkey Formatting

    private func formatHotkey(_ hotkey: String) -> String {
        guard !hotkey.isEmpty else { return "-" }
        var result = hotkey.lowercased()
        let replacements: [(String, String)] = [
            ("cmd", "⌘"), ("shift", "⇧"), ("alt", "⌥"),
            ("ctrl", "⌃"), ("space", "Space"), ("+", ""),
        ]
        for (from, to) in replacements {
            result = result.replacingOccurrences(of: from, with: to)
        }
        return result
    }

    // MARK: - Hotkeys Setup

    private func setupHotkeys() {
        let config = configManager.config
        hotkeyManager.configure(recordHotkey: config.recordHotkey, langHotkey: config.langHotkey)

        hotkeyManager.onToggleRecord = { [weak self] in
            self?.toggleRecording()
        }

        hotkeyManager.onCycleLanguage = { [weak self] in
            self?.cycleLanguage()
        }

        hotkeyManager.onCancelRecord = { [weak self] in
            self?.cancelRecording()
        }

        hotkeyManager.start()
    }

    // MARK: - Recording Actions

    @objc private func toggleRecording() {
        if audioRecorder.isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    /// Opens the streaming session for the selected engine and returns the engine actually used:
    /// without a Gemini API key the recording streams to Soniox instead (real-time transcript and
    /// 402 💸 handling as with the Soniox engine).
    private func makeStreamingSession(engine: STTEngine, language: String) -> (TranscriptionStreamingSession, STTEngine) {
        if engine == .gemini {
            if let geminiKey = configManager.resolvedGeminiApiKey() {
                return (GeminiLiveSession(apiKey: geminiKey, language: language), .gemini)
            }
            log("gemini api key missing (config gemini_api_key / ~/.config/gemini_api_key) — streaming with Soniox instead")
        }
        return (SonioxStreamingSession(apiKey: configManager.config.sonioxApiKey, language: language), .soniox)
    }

    /// A shadow Gemini session when `gemini_shadow_until` is in the future and a Gemini key resolves.
    /// Its log lines carry a "shadow " prefix so they never read as the primary engine's.
    private func makeShadowSession(language: String) -> GeminiLiveSession? {
        guard configManager.isGeminiShadowActive(),
              let geminiKey = configManager.resolvedGeminiApiKey() else { return nil }
        let shadow = GeminiLiveSession(apiKey: geminiKey, language: language, isShadow: true)
        shadow.onLog = { [weak self] message in
            DispatchQueue.main.async { self?.log("shadow \(message)") }
        }
        return shadow
    }

    /// Cancels the current recording's shadow session, if any.
    private func cancelShadowSession(reason: String) {
        guard let shadow = shadowSession else { return }
        shadowSession = nil
        shadow.cancel()
        log("shadow gemini cancelled reason=\(reason)")
    }

    private func startRecording() {
        let language = configManager.config.language
        refreshRedactionKeys()
        // Open the streaming session first; audio arriving before it connects is buffered
        let (session, engine) = makeStreamingSession(engine: configManager.engine, language: language)
        cancelShadowSession(reason: "stale")
        configurePrimarySession(session)
        session.start()
        streamingSession = session
        // Shadow only beside a Soniox primary; it gets the same chunks and nothing else
        let shadow = engine == .soniox ? makeShadowSession(language: language) : nil
        shadow?.start()
        shadowSession = shadow
        audioRecorder.onAudioChunk = makeChunkHandler(primary: session)
        beginRecording(engine: engine, language: language)
    }

    /// Feeds each chunk to `primary` (nil while reconnecting) and to the current shadow session.
    private func makeChunkHandler(primary: TranscriptionStreamingSession?) -> (Data) -> Void {
        let shadow = shadowSession
        return { [weak primary, weak shadow] chunk in
            primary?.append(chunk)
            shadow?.append(chunk)
        }
    }

    /// Wires a primary session's callbacks (before `start()`). Callbacks of a session that is no longer
    /// `streamingSession` (replaced, stopped or cancelled) are ignored.
    private func configurePrimarySession(_ session: TranscriptionStreamingSession) {
        // Hop to main so log writes don't interleave with the main-thread writer
        session.onLog = { [weak self] message in
            DispatchQueue.main.async { self?.log(message) }
        }
        session.onFailure = { [weak self, weak session] error in
            guard let self, let session,
                  self.streamingSession === session, self.audioRecorder.isRecording else { return }
            self.primarySessionFailed(error)
        }
        if let soniox = session as? SonioxStreamingSession {
            soniox.onFirstServerFrame = { [weak self, weak soniox] in
                guard let self, let soniox, self.streamingSession === soniox else { return }
                self.primarySessionResponding()
            }
        }
    }

    // MARK: - Reconnect While Recording

    /// The primary session failed while recording. A Soniox 402 aborts the recording (💸); anything else
    /// keeps recording and reconnects with a new Soniox session that gets the whole recording replayed.
    private func primarySessionFailed(_ error: Error, category: String? = nil) {
        if let exhausted = balanceExhaustedError(error) {
            audioRecorder.cancelRecording()
            clearStreamingSession()?.cancel()
            cancelShadowSession(reason: "aborted")
            showBalanceExhausted(exhausted, generation: recordingGeneration)
            flushDeferredClipboard()
            log("recording aborted: Soniox balance exhausted — \(error.localizedDescription)")
            return
        }
        let reason = category ?? failureCategory(error)
        if case .authRejected? = error as? SonioxStreamingSession.StreamingError {
            // Retrying with the same key won't help; keep recording so the audio is saved at stop
            detachFailedPrimary()
            reconnectWork?.cancel()
            reconnectWork = nil
            reconnectBlocked = true
            if outageStartedAt == nil { outageStartedAt = ProcessInfo.processInfo.systemUptime }
            updateStatusTitle()
            soundManager.playError()
            showNotification(title: "Soniox 인증 오류", body: "API 키가 거부되었습니다. 녹음은 계속되며, 멈추면 파일로 저장합니다.")
            log("soniox reconnect stopped reason=\(reason) (recording continues)")
            return
        }
        if recordingEngine == .gemini, configManager.config.sonioxApiKey.isEmpty {
            // Nothing to switch to: keep the failed Gemini session, whose finish() then falls back
            log("gemini failed while recording reason=\(reason); no Soniox key, keeping the fallback at stop")
            return
        }
        detachFailedPrimary()
        if outageStartedAt == nil { outageStartedAt = ProcessInfo.processInfo.systemUptime }
        updateStatusTitle()
        guard !reconnectBlocked else { return }
        scheduleReconnect(reason: reason, generation: recordingGeneration)
    }

    /// Cancels the failed primary session; chunks keep accumulating in the recorder (for the replay)
    /// and keep reaching the shadow session.
    private func detachFailedPrimary() {
        let failed = streamingSession
        streamingSession = nil
        audioRecorder.onAudioChunk = makeChunkHandler(primary: nil)
        failed?.cancel()
    }

    private func scheduleReconnect(reason: String, generation: Int) {
        reconnectWork?.cancel()
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delay = reconnectDelays[min(attempt - 1, reconnectDelays.count - 1)]
        let work = DispatchWorkItem { [weak self] in
            self?.attemptReconnect(attempt: attempt, reason: reason, generation: generation)
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Opens a new Soniox session, replays the whole recording into it and makes it the live sink.
    private func attemptReconnect(attempt: Int, reason: String, generation: Int) {
        guard generation == recordingGeneration, audioRecorder.isRecording, streamingSession == nil else { return }
        let session = SonioxStreamingSession(apiKey: configManager.config.sonioxApiKey, language: recordingLanguage)
        configurePrimarySession(session)
        session.start()
        streamingSession = session
        if recordingEngine != .soniox {
            log("primary engine switched \(recordingEngine.rawValue) → soniox")
            recordingEngine = .soniox
        }
        // Snapshot + sink switch is atomic in the recorder: no chunk is lost or sent twice
        let replayedBytes = audioRecorder.switchChunkSink(
            replayingRecordedAudioTo: { session.append($0) },
            handler: makeChunkHandler(primary: session)
        )
        log("soniox reconnect attempt=\(attempt) backlog=\(String(format: "%.1f", Double(replayedBytes) / 32000))s reason=\(reason)")
        // A handshake that hangs is caught by the liveness check (no server frame within `stallTimeout`)
        reconnectWork = nil
    }

    /// Every 2s while recording: a Soniox primary without any server frame for `stallTimeout` is
    /// replaced (`stalled`). A 402 it already recorded is handled as a 402, not retried.
    private func startLivenessTimer() {
        livenessTimer?.invalidate()
        let timer = Timer(timeInterval: 2, target: self, selector: #selector(checkPrimaryLiveness),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        livenessTimer = timer
    }

    @objc private func checkPrimaryLiveness() {
        guard audioRecorder.isRecording, let soniox = streamingSession as? SonioxStreamingSession else { return }
        // Checked and cancelled atomically on the session queue, so a pong that just arrived wins
        let check = soniox.cancelIfStale(
            connectionTimeout: stallTimeout,
            processingBacklog: processingStallBacklog,
            processingTimeout: processingStallTimeout
        )
        guard case .cancelled(let reason, let recorded) = check else { return }
        // A 402 or 401/403 it had recorded is handled as such, not retried
        if let recorded, case .balanceExhausted = recorded {
            primarySessionFailed(recorded)
            return
        }
        if let recorded, case .authRejected = recorded {
            primarySessionFailed(recorded)
            return
        }
        log("soniox \(reason)")
        let category = reason.hasPrefix("stalled_processing") ? "stalled_processing" : "stalled"
        primarySessionFailed(SonioxStreamingSession.StreamingError.connectionFailed(category), category: category)
    }

    /// The current primary session got its first server frame; ends an outage if one was in progress.
    private func primarySessionResponding() {
        reconnectWork?.cancel()
        reconnectWork = nil
        guard let started = outageStartedAt else { return }
        let attempt = reconnectAttempt
        outageStartedAt = nil
        reconnectAttempt = 0
        let afterMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        let backlog = Double(audioRecorder.recordedByteCount) / 32000
        log("soniox reconnected attempt=\(attempt) after=\(afterMs)ms backlog=\(String(format: "%.1f", backlog))s")
        if audioRecorder.isRecording { updateStatusTitle() }
    }

    /// Failure category for logs (never server message text).
    private func failureCategory(_ error: Error) -> String {
        if let streamingError = error as? SonioxStreamingSession.StreamingError {
            switch streamingError {
            case .connectionFailed: return "connection"
            case .server: return "server"
            case .balanceExhausted: return "balance"
            case .authRejected: return "auth"
            case .timeout: return "timeout"
            case .closed: return "closed"
            }
        }
        if let geminiError = error as? GeminiLiveSession.GeminiLiveError {
            return "gemini-\(geminiError.category)"
        }
        let nsError = error as NSError
        return "\(nsError.domain)/\(nsError.code)"
    }

    private func beginRecording(engine: STTEngine, language: String) {
        do {
            try audioRecorder.startRecording()
            recordingEngine = engine
            recordingLanguage = language
            log("recording start engine=\(engine.rawValue)\(shadowSession != nil ? " shadow=gemini" : "")")
            recordingGeneration += 1
            // The new recording owns the icon; an older fallback keeps running without its animation
            stopFallbackProgress()
            reconnectBlocked = false
            startLivenessTimer()
            balanceExhausted = false
            lastBalanceError = nil
            setStatusTitle("🔴")
            buildMenu()
            soundManager.playRecordStart()
        } catch {
            clearStreamingSession()?.cancel()
            cancelShadowSession(reason: "audio_error")
            showNotification(title: "오디오 오류", body: error.localizedDescription)
        }
    }

    private func balanceExhaustedError(_ error: Error) -> SonioxStreamingSession.StreamingError? {
        if let streamingError = error as? SonioxStreamingSession.StreamingError,
           case .balanceExhausted = streamingError {
            return streamingError
        }
        return nil
    }

    /// Shows 💸 (kept until the next recording starts), the notification and the top-up menu item.
    /// If a newer recording has started since `generation`, only the notification is shown;
    /// the icon and flag belong to the newer recording.
    private func showBalanceExhausted(_ error: SonioxStreamingSession.StreamingError, generation: Int) {
        let isCurrent = generation == recordingGeneration
        if isCurrent {
            balanceExhausted = true
            lastBalanceError = error
            soundManager.playError()
            updateStatusTitle()
            buildMenu()
        }
        let title: String
        var body: String
        if error.isMonthlyBudgetLimit {
            title = "Soniox 월간 한도 초과"
            body = "월간 사용 한도 초과 — console.soniox.com에서 한도를 올리거나 다음 달까지 기다려 주세요."
        } else if error.isBalanceLimitKindUnknown {
            title = "Soniox 잔액·한도 소진"
            body = "console.soniox.com에서 잔액과 월간 사용 한도를 확인해 주세요."
        } else {
            title = "Soniox 잔액 소진"
            body = "console.soniox.com에서 충전하거나 자동 충전(autopay)을 켜 주세요."
        }
        if let serverMessage = error.serverMessage, !serverMessage.isEmpty {
            // Redact before truncating, so a key cut at the boundary can't leak its prefix
            body += "\n\(String(redactAPIKeys(serverMessage, keys: currentAPIKeys()).prefix(120)))"
        }
        showNotification(title: title, body: body)
    }

    @objc private func openSonioxConsole() {
        if let url = URL(string: "https://console.soniox.com") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Detaches the audio callback, ends any reconnect cycle and returns the current session (if any).
    private func clearStreamingSession() -> TranscriptionStreamingSession? {
        reconnectWork?.cancel()
        reconnectWork = nil
        livenessTimer?.invalidate()
        livenessTimer = nil
        if outageStartedAt != nil {
            log("soniox reconnect stopped (recording ended) attempt=\(reconnectAttempt) connected=\(streamingSession == nil ? "none" : "pending")")
        }
        outageStartedAt = nil
        reconnectAttempt = 0
        reconnectBlocked = false
        audioRecorder.onAudioChunk = nil
        let session = streamingSession
        streamingSession = nil
        return session
    }

    private func stopRecording() {
        setStatusTitle("⏳")
        soundManager.playRecordStop()

        let stopTime = Date()
        let audioData = audioRecorder.stopRecording()
        let wasReconnecting = outageStartedAt != nil
        // The key was rejected during this recording: skip network retries at stop
        let authRejectedDuringRecording = reconnectBlocked
        let session = clearStreamingSession()
        let generation = recordingGeneration
        // A replacement that hasn't answered yet gets a short grace after the end frame (see transcribeAndPaste)
        var unconfirmedReplacement: SonioxStreamingSession?
        if wasReconnecting, let soniox = session as? SonioxStreamingSession, !soniox.hasReceivedServerFrame() {
            unconfirmedReplacement = soniox
        }

        guard !audioData.isEmpty else {
            cancelShadowSession(reason: "empty")
            // A 402 the session already recorded must still surface even though nothing is transcribed
            let recorded = session?.cancelReturningRecordedFailure()
            if let recorded, let exhausted = balanceExhaustedError(recorded) {
                showBalanceExhausted(exhausted, generation: generation)
                log("recording stopped empty: Soniox balance exhausted")
            } else {
                updateStatusTitle()
            }
            flushDeferredClipboard()
            return
        }

        let apiKey = configManager.config.sonioxApiKey
        let language = recordingLanguage
        let engine = recordingEngine
        let shadowTask = finishShadowSession(stopTime: stopTime)

        Task {
            await transcribeAndPaste(
                audioData: audioData,
                session: session,
                engine: engine,
                apiKey: apiKey,
                language: language,
                stopTime: stopTime,
                generation: generation,
                shadowTask: shadowTask,
                unconfirmedReplacement: unconfirmedReplacement,
                authRejectedDuringRecording: authRejectedDuringRecording
            )
        }
    }

    /// Detaches the shadow session and finishes it in the background, independent of the primary result.
    private func finishShadowSession(stopTime: Date) -> Task<ShadowOutcome, Never>? {
        guard let shadow = shadowSession else { return nil }
        shadowSession = nil
        return Task.detached {
            do {
                let text = try await shadow.finish()
                let elapsedMs = Int(Date().timeIntervalSince(stopTime) * 1000)
                let chars = text.trimmingCharacters(in: .whitespacesAndNewlines).count
                return ShadowOutcome(elapsedMs: elapsedMs, chars: chars, failureDetail: nil)
            } catch {
                let elapsedMs = Int(Date().timeIntervalSince(stopTime) * 1000)
                // Categories only: provider error text may echo transcript or escaped keys
                let recorded = shadow.recordedFailureSummary()
                let phase = recorded.phase ?? "finish"
                let category = recorded.category
                    ?? (error as? GeminiLiveSession.GeminiLiveError)?.category ?? "other"
                let detail = "phase=\(phase) error=\(category)"
                    .components(separatedBy: .newlines).joined(separator: " ")
                return ShadowOutcome(elapsedMs: elapsedMs, chars: nil, failureDetail: detail)
            }
        }
    }

    /// Logs one summary line for the shadow session once it is done (never its transcript text).
    private func logShadowOutcome(_ task: Task<ShadowOutcome, Never>, sonioxChars: Int?, sonioxMode: String) {
        Task.detached { [weak self] in
            let outcome = await task.value
            let soniox = "sonioxChars=\(sonioxChars.map(String.init) ?? "-") sonioxMode=\(sonioxMode)"
            if let chars = outcome.chars {
                self?.log("shadow gemini ok elapsed=\(outcome.elapsedMs)ms chars=\(chars) \(soniox)")
            } else {
                self?.log("shadow gemini failed \(outcome.failureDetail ?? "-") elapsed=\(outcome.elapsedMs)ms \(soniox)")
            }
        }
    }

    @objc private func cancelRecording() {
        guard audioRecorder.isRecording else { return }
        audioRecorder.cancelRecording()
        clearStreamingSession()?.cancel()
        cancelShadowSession(reason: "cancelled")
        soundManager.playCancel()
        updateStatusTitle()
        showNotification(title: "음성 인식", body: "녹음이 취소되었습니다.")
        flushDeferredClipboard()
    }

    // MARK: - Transcription

    private func transcribeAndPaste(
        audioData: Data,
        session: TranscriptionStreamingSession?,
        engine: STTEngine,
        apiKey: String,
        language: String,
        stopTime: Date,
        generation: Int,
        shadowTask: Task<ShadowOutcome, Never>? = nil,
        unconfirmedReplacement: SonioxStreamingSession? = nil,
        authRejectedDuringRecording: Bool = false
    ) async {
        // Primary result for the shadow comparison line ("-" chars when it failed)
        var sonioxChars: Int?
        var sonioxMode = "failed"
        defer {
            if let shadowTask {
                logShadowOutcome(shadowTask, sonioxChars: sonioxChars, sonioxMode: sonioxMode)
            }
        }
        do {
            var text: String?
            var mode = "fallback"
            // The engine that produced the text; the fallback is always the Soniox batch transcription
            var producedBy = STTEngine.soniox
            if let session {
                // A reconnected session may still be working through the replayed backlog
                var catchUpToken: Int?
                if let soniox = session as? SonioxStreamingSession {
                    let audioSeconds = Double(audioData.count) / 32000
                    catchUpToken = await MainActor.run {
                        beginCatchUpProgress(soniox, audioSeconds: audioSeconds, generation: generation)
                    }
                }
                // A replacement that hasn't answered yet gets `replacementStartGrace` after its end frame has
                // actually been sent to produce a first frame; otherwise the session cancels itself (finish
                // throws, logged as "stream abandoned") and the batch takes over
                unconfirmedReplacement?.abandonIfNoFirstFrame(grace: replacementStartGrace)
                let finishResult: Result<String, Error>
                do {
                    finishResult = .success(try await session.finish())
                } catch {
                    finishResult = .failure(error)
                }
                if let catchUpToken {
                    await MainActor.run { stopFallbackProgress(token: catchUpToken) }
                }
                switch finishResult {
                case .success(let streamed):
                    text = streamed
                    mode = "streaming"
                    producedBy = engine
                case .failure(let error):
                    // No point retrying through the fallback when the account has no balance or the key was
                    // rejected: the catch below shows 💸 / keeps the WAV with the auth notice
                    if balanceExhaustedError(error) != nil { throw error }
                    if case .authRejected? = error as? SonioxStreamingSession.StreamingError { throw error }
                    log("streaming failed engine=\(engine.rawValue), using Soniox fallback: \(error.localizedDescription)")
                }
            }
            if text == nil, authRejectedDuringRecording {
                // The key was already rejected while recording: save the audio, no network retries
                throw SonioxStreamingSession.StreamingError.authRejected("during recording")
            }
            if text == nil {
                // The batch runs at about real time, so show its progress instead of a static ⏳
                let audioSeconds = Double(audioData.count) / 32000
                let token = await MainActor.run {
                    startFallbackProgress(audioSeconds: audioSeconds, generation: generation)
                }
                do {
                    text = try await sonioxService.transcribe(
                        audioData: audioData,
                        apiKey: apiKey,
                        language: language,
                        onProgress: fallbackProgressHandler(token: token)
                    )
                } catch {
                    await MainActor.run { stopFallbackProgress(token: token) }
                    throw error
                }
                await MainActor.run { stopFallbackProgress(token: token) }
            }
            let elapsedMs = Int(Date().timeIntervalSince(stopTime) * 1000)
            log("transcribe ready mode=\(mode) engine=\(producedBy.rawValue) selected=\(engine.rawValue) elapsed=\(elapsedMs)ms audioBytes=\(audioData.count)")

            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            sonioxChars = trimmed.count
            sonioxMode = mode

            await MainActor.run { deliverTranscript(trimmed, generation: generation, fromPendingRetry: false) }
        } catch {
            if let exhausted = balanceExhaustedError(error) {
                log("transcribe aborted: Soniox balance exhausted")
                await MainActor.run {
                    showBalanceExhausted(exhausted, generation: generation)
                    flushDeferredClipboard()
                }
                return
            }
            // Rejected key: keep the recording, no automatic retry
            if case .authRejected? = error as? SonioxStreamingSession.StreamingError {
                do {
                    let wavURL = try savePendingRecording(audioData)
                    log("pending saved reason=auth (no retry) audioBytes=\(audioData.count) path=\(wavURL.path)")
                    await MainActor.run {
                        soundManager.playError()
                        showNotification(title: "Soniox 인증 오류", body: "API 키를 확인해 주세요. 녹음 파일: \(wavURL.path)")
                        if generation == recordingGeneration { updateStatusTitle() }
                        buildMenu()
                        flushDeferredClipboard()
                    }
                    return
                } catch let saveError {
                    log("pending save failed: \(saveError.localizedDescription)")
                }
            }
            // Offline: keep the recording and retry instead of discarding it
            if isConnectionError(error) {
                do {
                    let wavURL = try savePendingRecording(audioData)
                    log("pending saved reason=\(failureCategory(error)) audioBytes=\(audioData.count) path=\(wavURL.path)")
                    await MainActor.run {
                        startPendingRetry(wavURL: wavURL, audioData: audioData, apiKey: apiKey,
                                          language: language, generation: generation)
                    }
                    return
                } catch let saveError {
                    log("pending save failed: \(saveError.localizedDescription)")
                }
            }
            await MainActor.run {
                soundManager.playError()
                // Redact before truncating, so a key cut at the boundary can't leak its prefix
                let message = String(redactAPIKeys(error.localizedDescription, keys: currentAPIKeys()).prefix(160))
                showNotification(title: "오류", body: message)
                if generation == recordingGeneration { updateStatusTitle() }
                buildMenu()
                flushDeferredClipboard()
            }
        }
    }

    /// History, clipboard, auto-paste, sound and icon for a finished transcript (main thread).
    /// A newer recording owns the status icon; late results only do their history/clipboard work.
    /// `fromPendingRetry`: a saved offline recording finished minutes later; the focus may be anywhere by
    /// now, so it is never auto-pasted, only put in history and the clipboard and announced.
    private func deliverTranscript(_ trimmed: String, generation: Int, fromPendingRetry: Bool) {
        let isCurrent = generation == recordingGeneration
        if !trimmed.isEmpty {
            // Add to history
            transcriptionHistory.insert(trimmed, at: 0)
            if transcriptionHistory.count > 10 {
                transcriptionHistory = Array(transcriptionHistory.prefix(10))
            }
            // Rebuild now so the history items' tags match the array, whatever the generation
            buildMenu()

            if fromPendingRetry {
                // Never touch the clipboard under a recording or a ⌘V that is scheduled or just posted (it
                // would paste this text into that recording's destination); write it once both are over
                deferredClipboardTexts.append(trimmed)
                flushDeferredClipboard()
            } else {
                writeClipboard(trimmed)
                // This newer result owns the clipboard; saved recordings' texts stay in history and .txt files
                dropDeferredClipboardTexts()
                if configManager.config.autoPaste {
                    // Auto paste, unless a recording starts within the delay (it owns the focus then). The
                    // clipboard keeps this text until `pasteSettle` after the ⌘V was posted.
                    let generationAtDelivery = recordingGeneration
                    pastesInFlight += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                        guard let self else { return }
                        if self.recordingGeneration == generationAtDelivery { self.simulatePaste() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + self.pasteSettle) { [weak self] in
                            guard let self else { return }
                            self.pastesInFlight -= 1
                            self.flushDeferredClipboard()
                        }
                    }
                }
            }

            soundManager.playTranscribeComplete()

            // Show checkmark then revert (updateStatusTitle returns to 💸 while the balance flag is set)
            if isCurrent {
                setStatusTitle("✅")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self, generation == self.recordingGeneration else { return }
                    self.updateStatusTitle()
                    self.buildMenu()
                }
            }
        } else {
            showNotification(title: "음성 인식", body: "인식된 텍스트가 없습니다.")
            if isCurrent { updateStatusTitle() }
            buildMenu()
            flushDeferredClipboard()
        }
    }

    private func writeClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Writes saved recordings' deferred transcripts (oldest first, a blank line between) once no recording
    /// and no scheduled or just-posted ⌘V own the clipboard.
    private func flushDeferredClipboard() {
        guard !deferredClipboardTexts.isEmpty, !audioRecorder.isRecording, pastesInFlight == 0 else { return }
        let text = deferredClipboardTexts.joined(separator: "\n\n")
        let count = deferredClipboardTexts.count
        deferredClipboardTexts.removeAll()
        writeClipboard(text)
        log("pending clipboard copied count=\(count)")
    }

    /// A newer normal result took the clipboard: deferred saved transcripts are not copied (they stay in
    /// history and in their .txt files next to the pending folder's WAVs).
    private func dropDeferredClipboardTexts() {
        guard !deferredClipboardTexts.isEmpty else { return }
        log("pending clipboard copy skipped count=\(deferredClipboardTexts.count) (newer result)")
        deferredClipboardTexts.removeAll()
        showNotification(
            title: "음성 인식",
            body: "새 전사가 클립보드를 차지해 저장된 녹음 전사는 복사하지 않았습니다. 최근 전사 메뉴와 텍스트 파일(~/Library/Application Support/Malgeul/pending/)에 있습니다."
        )
    }

    // MARK: - Pending Recordings (offline)

    /// Errors worth retrying later: the network/server couldn't be reached, a timeout, or a transient
    /// Soniox code (408, 429, 5xx incl. 503). 400-type, 401/403 and 402 are final.
    private func isConnectionError(_ error: Error) -> Bool {
        if let streamingError = error as? SonioxStreamingSession.StreamingError {
            return streamingError.isTransient
        }
        let domain = (error as NSError).domain
        return domain == NSURLErrorDomain || domain == NSPOSIXErrorDomain
    }

    /// Writes the recording as a 16kHz mono s16 WAV to ~/Library/Application Support/Malgeul/pending/.
    private func savePendingRecording(_ audioData: Data) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = support.appendingPathComponent("Malgeul/pending", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        // The UUID keeps two saves in the same millisecond apart; each retry job owns exactly its file
        let suffix = UUID().uuidString.prefix(8)
        let url = directory.appendingPathComponent("\(formatter.string(from: Date()))-\(suffix).wav")
        try wavFileData(pcm16kMono: audioData).write(to: url, options: .atomic)
        return url
    }

    /// Announces the saved recording and retries its batch transcription in the background (main thread).
    private func startPendingRetry(wavURL: URL, audioData: Data, apiKey: String, language: String, generation: Int) {
        soundManager.playError()
        showNotification(title: "음성 인식", body: "네트워크가 끊겨 녹음을 저장했습니다. 연결되면 자동으로 전사합니다")
        showPendingWaiting(generation: generation)
        flushDeferredClipboard()
        Task {
            await retryPendingTranscription(
                wavURL: wavURL, audioData: audioData, apiKey: apiKey, language: language, generation: generation
            )
        }
    }

    /// 📡 while this recording's saved audio waits for the network, only while it owns the icon.
    private func showPendingWaiting(generation: Int) {
        // Only the newest pending job owns the waiting state
        guard generation >= (pendingWaitGeneration ?? Int.min) else { return }
        pendingWaitGeneration = generation
        guard generation == recordingGeneration, !audioRecorder.isRecording else { return }
        updateStatusTitle()
    }

    /// This recording's saved audio is no longer waiting (an attempt runs, or the job ended).
    private func clearPendingWaiting(generation: Int) {
        if pendingWaitGeneration == generation { pendingWaitGeneration = nil }
    }

    /// Retries the batch transcription every `pendingRetryInterval`; no request starts after
    /// `pendingRetryLimit`. The WAV is deleted only after a non-empty transcript was delivered
    /// (clipboard + history + notification, never auto-paste); otherwise it is kept and its path shown.
    private func retryPendingTranscription(
        wavURL: URL, audioData: Data, apiKey: String, language: String, generation: Int
    ) async {
        let started = ProcessInfo.processInfo.systemUptime
        let audioSeconds = Double(audioData.count) / 32000
        var attempt = 0
        var giveUpReason = "time_limit"
        while true {
            try? await Task.sleep(nanoseconds: UInt64(pendingRetryInterval * 1_000_000_000))
            let token = await MainActor.run { () -> Int? in
                clearPendingWaiting(generation: generation)
                return startFallbackProgress(audioSeconds: audioSeconds, generation: generation, notify: false)
            }
            // The cutoff is checked right before the request (after the main-actor hop), so none starts after it
            guard ProcessInfo.processInfo.systemUptime - started < pendingRetryLimit else {
                await MainActor.run { stopFallbackProgress(token: token) }
                break
            }
            attempt += 1
            do {
                let text = try await sonioxService.transcribe(
                    audioData: audioData,
                    apiKey: apiKey,
                    language: language,
                    onProgress: fallbackProgressHandler(token: token)
                )
                await MainActor.run { stopFallbackProgress(token: token) }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let waitedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                log("pending transcribed attempt=\(attempt) waited=\(waitedMs)ms chars=\(trimmed.count) audioBytes=\(audioData.count)")
                guard !trimmed.isEmpty else {
                    // Nothing recognized: the recording may still matter, so keep it
                    log("pending kept (empty transcript) path=\(wavURL.path)")
                    await MainActor.run {
                        showNotification(title: "음성 인식", body: "저장된 녹음에서 인식된 텍스트가 없습니다. 녹음 파일: \(wavURL.path)")
                        if generation == recordingGeneration { updateStatusTitle() }
                    }
                    return
                }
                // Store the transcript durably (sidecar .txt, kept) before the WAV goes, so quitting while its
                // clipboard copy is deferred loses nothing; if that write fails the WAV stays
                let textURL = wavURL.deletingPathExtension().appendingPathExtension("txt")
                var textSaved = false
                do {
                    try Data(trimmed.utf8).write(to: textURL, options: .atomic)
                    textSaved = true
                } catch {
                    log("pending text save failed path=\(textURL.path): \(error.localizedDescription) — keeping the WAV")
                }
                let fileNote = textSaved ? "텍스트 파일: \(textURL.path)" : "녹음 파일: \(wavURL.path)"
                await MainActor.run {
                    deliverTranscript(trimmed, generation: generation, fromPendingRetry: true)
                    showNotification(
                        title: "음성 인식",
                        body: deferredClipboardTexts.isEmpty
                            ? "저장된 녹음 전사 완료 — 클립보드에 복사했습니다. \(fileNote)"
                            : "저장된 녹음 전사 완료 — 지금 녹음·붙여넣기가 끝나면 클립보드에 복사합니다(그 사이 새 전사가 나오면 복사하지 않음). \(fileNote)"
                    )
                }
                if textSaved {
                    do {
                        try FileManager.default.removeItem(at: wavURL)
                    } catch {
                        log("pending delete failed path=\(wavURL.path): \(error.localizedDescription)")
                    }
                }
                return
            } catch {
                await MainActor.run { stopFallbackProgress(token: token) }
                if let exhausted = balanceExhaustedError(error) {
                    log("pending retry stopped attempt=\(attempt): Soniox balance exhausted, kept path=\(wavURL.path)")
                    await MainActor.run {
                        showBalanceExhausted(exhausted, generation: generation)
                        showNotification(title: "음성 인식", body: "녹음 파일은 보관했습니다: \(wavURL.path)")
                    }
                    return
                }
                if case .authRejected? = error as? SonioxStreamingSession.StreamingError {
                    log("pending retry stopped attempt=\(attempt) reason=auth kept path=\(wavURL.path)")
                    await MainActor.run {
                        soundManager.playError()
                        showNotification(title: "Soniox 인증 오류", body: "API 키를 확인해 주세요. 녹음 파일: \(wavURL.path)")
                        if generation == recordingGeneration, !audioRecorder.isRecording { updateStatusTitle() }
                    }
                    return
                }
                guard isConnectionError(error) else {
                    giveUpReason = failureCategory(error)
                    break
                }
                log("pending retry attempt=\(attempt) failed reason=\(failureCategory(error))")
                await MainActor.run { showPendingWaiting(generation: generation) }
            }
        }
        log("pending gave up attempts=\(attempt) reason=\(giveUpReason) kept path=\(wavURL.path)")
        await MainActor.run {
            clearPendingWaiting(generation: generation)
            soundManager.playError()
            showNotification(title: "음성 인식", body: "녹음을 전사하지 못했습니다. 녹음 파일: \(wavURL.path)")
            if generation == recordingGeneration, !audioRecorder.isRecording { updateStatusTitle() }
        }
    }

    // MARK: - Fallback Progress

    private func makeProgressToken() -> Int {
        progressTokenCounter += 1
        return progressTokenCounter
    }

    /// Starts animating the icon for this recording's batch fallback or catch-up (main thread), with the
    /// fallback notification when `notify`. Returns the animation's token for its progress callbacks and
    /// stop, or nil (nothing shown) if a newer recording owns the icon.
    @discardableResult
    private func startFallbackProgress(
        audioSeconds: Double, generation: Int, initialProgress: Double = 0, notify: Bool = true, token: Int? = nil
    ) -> Int? {
        // A newer recording owns the UI: an older fallback stays silent until its result arrives
        guard generation == recordingGeneration else { return nil }
        if notify {
            let estimate = max(1, Int((audioSeconds * fallbackSpeedRatio).rounded()))
            showNotification(title: "음성 인식", body: "실시간 전사에 실패해 녹음 전체를 다시 전사합니다 (약 \(estimate)초)")
        }
        stopFallbackProgress()
        let token = token ?? makeProgressToken()
        let state = FallbackProgress(generation: generation, token: token, audioSeconds: audioSeconds,
                                     progress: initialProgress)
        fallbackProgress = state
        // ~6 fps; .common keeps it running while the menu is open
        let timer = Timer(timeInterval: 1.0 / 6, target: self, selector: #selector(renderFallbackProgress),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        state.timer = timer
        renderFallbackProgress()
        return token
    }

    /// Records real progress (0...1) for the animation `token`; ignored once that animation has stopped
    /// or another one replaced it (e.g. a failed retry's late callback).
    private func updateFallbackProgress(_ progress: Double, token: Int?) {
        guard let token, let state = fallbackProgress, state.token == token, progress > state.progress else { return }
        state.progress = progress
        state.progressAt = ProcessInfo.processInfo.systemUptime
    }

    /// After stop, shows the progress indicator while a (reconnected) streaming session works through
    /// audio it hasn't processed yet, if the expected wait is over ~1.5s (main thread).
    /// Returns the animation token when shown.
    private func beginCatchUpProgress(_ session: SonioxStreamingSession, audioSeconds: Double, generation: Int) -> Int? {
        guard generation == recordingGeneration, audioSeconds > 0 else { return nil }
        let totalMs = audioSeconds * 1000
        let token = makeProgressToken()
        let state = session.observeProgress(catchUpProgressHandler(totalMs: totalMs, token: token))
        let backlogSeconds = max(0, totalMs - state.processedMs) / 1000
        guard backlogSeconds * fallbackSpeedRatio > 1.5 else { return nil }
        log("soniox catch-up backlog=\(String(format: "%.1f", backlogSeconds))s")
        return startFallbackProgress(audioSeconds: audioSeconds, generation: generation,
                                     initialProgress: min(1, state.processedMs / totalMs), notify: false, token: token)
    }

    /// Processed-position callback of a streaming session (session queue); hops to main.
    private func catchUpProgressHandler(totalMs: Double, token: Int) -> (Double) -> Void {
        { [weak self] processedMs in
            DispatchQueue.main.async {
                self?.updateFallbackProgress(min(1, processedMs / totalMs), token: token)
            }
        }
    }

    /// Progress callback for `SonioxService.transcribe` (called on a background thread); hops to main.
    private func fallbackProgressHandler(token: Int?) -> (Double) -> Void {
        { [weak self] progress in
            DispatchQueue.main.async { self?.updateFallbackProgress(progress, token: token) }
        }
    }

    /// Stops the animation `token` (any animation when called without one). The caller restores the icon.
    private func stopFallbackProgress(token: Int?) {
        guard let token, let state = fallbackProgress, state.token == token else { return }
        stopFallbackProgress()
    }

    private func stopFallbackProgress() {
        guard let state = fallbackProgress else { return }
        state.timer?.invalidate()
        fallbackProgress = nil
    }

    /// Spinner frame + percent + estimated time left, e.g. "◑ 42% 0:37".
    @objc private func renderFallbackProgress() {
        guard let state = fallbackProgress, state.generation == recordingGeneration else {
            stopFallbackProgress()
            return
        }
        let frames = ["◐", "◓", "◑", "◒"]
        state.frame = (state.frame + 1) % frames.count
        // Epsilon so float error (0.58 * 100 = 57.999…) doesn't show one point low
        let percent = min(100, Int(state.progress * 100 + 1e-9))
        var text = "\(frames[state.frame]) \(percent)%"
        // Estimate at the last progress update, counting down between updates; hidden once it runs out
        let remaining = state.audioSeconds * (1 - state.progress) * fallbackSpeedRatio
            - (ProcessInfo.processInfo.systemUptime - state.progressAt)
        if remaining >= 1 {
            let seconds = Int(remaining.rounded(.up))
            text += String(format: " %d:%02d", seconds / 60, seconds % 60)
        }
        // Monospaced digits so the menu bar item doesn't jitter as the numbers change;
        // setting `title` later (✅, 🎤, …) replaces this attributed title
        let size = statusItem.button?.font?.pointSize ?? NSFont.systemFontSize
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        statusItem.button?.attributedTitle = NSAttributedString(string: text, attributes: [.font: font])
    }

    // MARK: - Log

    /// Safe from any thread: lines are timestamped now and written in order on `logQueue`, API keys redacted.
    private func log(_ msg: String) {
        let timestamp = Date()
        logQueue.async { [self] in
            let line = "[\(timestamp)] \(redactAPIKeys(msg, keys: logRedactionKeys))\n"
            let path = "/tmp/malgeul.log"
            guard let data = line.data(using: .utf8) else { return }
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                FileManager.default.createFile(atPath: path, contents: data)
            }
        }
    }

    /// Current Soniox and Gemini keys, for redacting log lines and notification bodies.
    private func currentAPIKeys() -> [String] {
        [configManager.config.sonioxApiKey, configManager.resolvedGeminiApiKey() ?? ""]
    }

    /// Snapshots the keys for `logQueue` (call on the main queue, where the config is read).
    private func refreshRedactionKeys() {
        let keys = currentAPIKeys()
        logQueue.async { [self] in logRedactionKeys = keys }
    }

    // MARK: - Auto Paste (Cmd+V simulation)

    private func simulatePaste() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true)
        keyDown?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        keyUp?.flags = .maskCommand
        keyUp?.post(tap: .cghidEventTap)
    }

    // MARK: - Settings Actions

    @objc private func cycleLanguage() {
        let order = ["ko", "en"]
        let current = configManager.config.language
        let currentIndex = order.firstIndex(of: current) ?? 0
        let next = order[(currentIndex + 1) % order.count]

        configManager.update { $0.language = next }
        updateStatusTitle()
        buildMenu()
        let name = langNames[next] ?? next
        showNotification(title: "음성 인식", body: "전사 언어 전환: \(name)")
    }

    @objc private func toggleAutoPaste() {
        let current = configManager.config.autoPaste
        configManager.update { $0.autoPaste = !current }
        buildMenu()
        let status = configManager.config.autoPaste ? "활성화" : "비활성화"
        showNotification(title: "자동 붙여넣기", body: "\(status)되었습니다.")
    }

    @objc private func toggleSoundFeedback() {
        let current = configManager.config.soundFeedback
        configManager.update { $0.soundFeedback = !current }
        buildMenu()
        let status = configManager.config.soundFeedback ? "활성화" : "비활성화"
        showNotification(title: "사운드 피드백", body: "\(status)되었습니다.")
    }

    @objc private func setRecordHotkey(_ sender: NSMenuItem) {
        guard let hotkey = sender.representedObject as? String else { return }
        configManager.update { $0.recordHotkey = hotkey }
        hotkeyManager.configure(
            recordHotkey: configManager.config.recordHotkey,
            langHotkey: configManager.config.langHotkey
        )
        hotkeyManager.start()
        buildMenu()
        showNotification(title: "음성 인식", body: "녹음 단축키: \(formatHotkey(hotkey))")
    }

    @objc private func setLanguage(_ sender: NSMenuItem) {
        guard let lang = sender.representedObject as? String else { return }
        configManager.update { $0.language = lang }
        updateStatusTitle()
        buildMenu()
        let name = langNames[lang] ?? lang
        showNotification(title: "음성 인식", body: "전사 언어: \(name)")
    }

    @objc private func setEngine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let engine = STTEngine(rawValue: raw) else { return }
        let saved = configManager.update { $0.sttEngine = engine.rawValue }
        buildMenu()
        guard saved else {
            log("config save failed (stt_engine=\(engine.rawValue)): \(configManager.lastSaveError ?? "-")")
            showNotification(
                title: "설정 저장 실패",
                body: "전사 엔진을 \(engine.displayName)(으)로 바꿨지만 config.json에 저장하지 못했습니다. 앱을 다시 켜면 이전 설정으로 돌아갑니다."
            )
            return
        }
        // Applies from the next recording; a recording in progress keeps its engine
        showNotification(title: "음성 인식", body: "전사 엔진: \(engine.displayName)")
    }

    @objc private func copyHistoryItem(_ sender: NSMenuItem) {
        let index = sender.tag
        guard index < transcriptionHistory.count else { return }
        let text = transcriptionHistory[index]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let preview = text.count > 30 ? String(text.prefix(30)) + "..." : text
        showNotification(title: "클립보드 복사", body: "복사됨: \(preview)")
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func showNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        // Server messages (e.g. a 402 error_message) may echo a key back
        content.body = redactAPIKeys(body, keys: currentAPIKeys())
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Quit

    @objc private func quitApp() {
        hotkeyManager.stop()
        NSApp.terminate(nil)
    }
}
