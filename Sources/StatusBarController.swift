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

    private func updateStatusTitle() {
        let badge = langBadge[configManager.config.language] ?? configManager.config.language.uppercased()
        statusItem.button?.title = "\(balanceExhausted ? "💸" : "🎤")\(badge)"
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

    private func startRecording() {
        let language = configManager.config.language
        refreshRedactionKeys()
        // Open the streaming session first; audio arriving before it connects is buffered
        let (session, engine) = makeStreamingSession(engine: configManager.engine, language: language)
        // Hop to main so log writes don't interleave with the main-thread writer
        session.onLog = { [weak self] message in
            DispatchQueue.main.async { self?.log(message) }
        }
        // Only the Soniox session reports failures while recording; Gemini keeps recording and falls back later
        session.onFailure = { [weak self, weak session] error in
            guard let self, let session,
                  self.streamingSession === session, self.audioRecorder.isRecording else { return }
            self.audioRecorder.cancelRecording()
            self.clearStreamingSession()?.cancel()
            if let exhausted = self.balanceExhaustedError(error) {
                self.showBalanceExhausted(exhausted, generation: self.recordingGeneration)
                self.log("recording aborted: Soniox balance exhausted — \(error.localizedDescription)")
                return
            }
            self.soundManager.playError()
            self.setStatusTitle("⚠️")
            let generation = self.recordingGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                // Only clear this recording's warning; don't overwrite a newer status like ⏳ or a newer ⚠️
                guard let self, generation == self.recordingGeneration, !self.audioRecorder.isRecording,
                      self.statusItem.button?.title.hasPrefix("⚠️") == true else { return }
                self.updateStatusTitle()
            }
            self.showNotification(title: "음성 인식", body: "서버 연결이 끊겼습니다. 다시 녹음해 주세요.")
            self.log("recording aborted: stream disconnected — \(error.localizedDescription)")
        }
        session.start()
        streamingSession = session
        audioRecorder.onAudioChunk = { [weak session] chunk in
            session?.append(chunk)
        }
        beginRecording(engine: engine, language: language)
    }

    private func beginRecording(engine: STTEngine, language: String) {
        do {
            try audioRecorder.startRecording()
            recordingEngine = engine
            recordingLanguage = language
            log("recording start engine=\(engine.rawValue)")
            recordingGeneration += 1
            balanceExhausted = false
            lastBalanceError = nil
            setStatusTitle("🔴")
            buildMenu()
            soundManager.playRecordStart()
        } catch {
            clearStreamingSession()?.cancel()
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

    /// Detaches the audio callback and returns the current session (if any).
    private func clearStreamingSession() -> TranscriptionStreamingSession? {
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
        let session = clearStreamingSession()
        let generation = recordingGeneration

        guard !audioData.isEmpty else {
            // A 402 the session already recorded must still surface even though nothing is transcribed
            let recorded = session?.cancelReturningRecordedFailure()
            if let recorded, let exhausted = balanceExhaustedError(recorded) {
                showBalanceExhausted(exhausted, generation: generation)
                log("recording stopped empty: Soniox balance exhausted")
            } else {
                updateStatusTitle()
            }
            return
        }

        let apiKey = configManager.config.sonioxApiKey
        let language = recordingLanguage
        let engine = recordingEngine

        Task {
            await transcribeAndPaste(
                audioData: audioData,
                session: session,
                engine: engine,
                apiKey: apiKey,
                language: language,
                stopTime: stopTime,
                generation: generation
            )
        }
    }

    @objc private func cancelRecording() {
        guard audioRecorder.isRecording else { return }
        audioRecorder.cancelRecording()
        clearStreamingSession()?.cancel()
        soundManager.playCancel()
        updateStatusTitle()
        showNotification(title: "음성 인식", body: "녹음이 취소되었습니다.")
    }

    // MARK: - Transcription

    private func transcribeAndPaste(
        audioData: Data,
        session: TranscriptionStreamingSession?,
        engine: STTEngine,
        apiKey: String,
        language: String,
        stopTime: Date,
        generation: Int
    ) async {
        do {
            var text: String?
            var mode = "fallback"
            // The engine that produced the text; the fallback is always the Soniox batch transcription
            var producedBy = STTEngine.soniox
            if let session {
                do {
                    text = try await session.finish()
                    mode = "streaming"
                    producedBy = engine
                } catch {
                    // No point retrying through the fallback when the account has no balance
                    if balanceExhaustedError(error) != nil { throw error }
                    log("streaming failed engine=\(engine.rawValue), using Soniox fallback: \(error.localizedDescription)")
                }
            }
            if text == nil {
                text = try await sonioxService.transcribe(
                    audioData: audioData,
                    apiKey: apiKey,
                    language: language
                )
            }
            let elapsedMs = Int(Date().timeIntervalSince(stopTime) * 1000)
            log("transcribe ready mode=\(mode) engine=\(producedBy.rawValue) selected=\(engine.rawValue) elapsed=\(elapsedMs)ms audioBytes=\(audioData.count)")

            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run {
                // A newer recording owns the status icon now; late results only do their paste/clipboard work
                let isCurrent = generation == recordingGeneration
                if !trimmed.isEmpty {
                    // Add to history
                    transcriptionHistory.insert(trimmed, at: 0)
                    if transcriptionHistory.count > 10 {
                        transcriptionHistory = Array(transcriptionHistory.prefix(10))
                    }
                    // Rebuild now so the history items' tags match the array, whatever the generation
                    buildMenu()

                    // Copy to clipboard
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(trimmed, forType: .string)

                    // Auto paste
                    if configManager.config.autoPaste {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                            self?.simulatePaste()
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
                }
            }
        } catch {
            if let exhausted = balanceExhaustedError(error) {
                log("transcribe aborted: Soniox balance exhausted")
                await MainActor.run { showBalanceExhausted(exhausted, generation: generation) }
                return
            }
            await MainActor.run {
                soundManager.playError()
                // Redact before truncating, so a key cut at the boundary can't leak its prefix
                let message = String(redactAPIKeys(error.localizedDescription, keys: currentAPIKeys()).prefix(160))
                showNotification(title: "오류", body: message)
                if generation == recordingGeneration { updateStatusTitle() }
                buildMenu()
            }
        }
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
