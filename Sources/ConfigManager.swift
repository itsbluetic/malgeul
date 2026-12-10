import Foundation

struct AppConfig: Codable {
    var recordHotkey: String
    var langHotkey: String
    var language: String
    var model: String
    var sttEngine: String
    var sonioxApiKey: String
    var geminiApiKey: String
    var autoPaste: Bool
    var soundFeedback: Bool

    enum CodingKeys: String, CodingKey {
        case recordHotkey = "record_hotkey"
        case langHotkey = "lang_hotkey"
        case language
        case model
        case sttEngine = "stt_engine"
        case sonioxApiKey = "soniox_api_key"
        case geminiApiKey = "gemini_api_key"
        case autoPaste = "auto_paste"
        case soundFeedback = "sound_feedback"
    }

    static let defaultConfig = AppConfig(
        recordHotkey: "ctrl+alt",
        langHotkey: "alt+l",
        language: "ko",
        model: "mlx-community/whisper-large-v3-turbo",
        sttEngine: STTEngine.gemini.rawValue,
        sonioxApiKey: "",
        geminiApiKey: "",
        autoPaste: true,
        soundFeedback: true
    )
}

final class ConfigManager {
    static let shared = ConfigManager()

    private let configPath: URL
    private(set) var config: AppConfig
    /// Why the last save failed (nil after a successful save). The in-memory config still applies.
    private(set) var lastSaveError: String?

    private init() {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let configDir = homeDir.appendingPathComponent(".config/voice-recorder")
        self.configPath = configDir.appendingPathComponent("config.json")
        self.config = AppConfig.defaultConfig
        load()
    }

    func load() {
        guard FileManager.default.fileExists(atPath: configPath.path) else {
            save()
            return
        }
        do {
            let data = try Data(contentsOf: configPath)
            // Decode into a dictionary first to merge with defaults
            let decoder = JSONDecoder()
            var loaded = try decoder.decode(AppConfig.self, from: data)

            // Handle legacy "hotkey" key
            if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if dict["record_hotkey"] == nil, let legacy = dict["hotkey"] as? String {
                    loaded.recordHotkey = legacy
                }
            }

            config = loaded
        } catch {
            // If decoding fails, try partial merge with defaults
            if let data = try? Data(contentsOf: configPath),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let defaults = AppConfig.defaultConfig
                // `stt_engine` was written but never read before Gemini support, so a config without
                // `gemini_api_key` (pre-Gemini) gets the new default engine instead of its stale "soniox".
                let isPreGeminiConfig = dict["gemini_api_key"] == nil
                config = AppConfig(
                    recordHotkey: dict["record_hotkey"] as? String ?? dict["hotkey"] as? String ?? defaults.recordHotkey,
                    langHotkey: dict["lang_hotkey"] as? String ?? defaults.langHotkey,
                    language: dict["language"] as? String ?? defaults.language,
                    model: dict["model"] as? String ?? defaults.model,
                    sttEngine: isPreGeminiConfig ? defaults.sttEngine : (dict["stt_engine"] as? String ?? defaults.sttEngine),
                    sonioxApiKey: dict["soniox_api_key"] as? String ?? defaults.sonioxApiKey,
                    geminiApiKey: dict["gemini_api_key"] as? String ?? defaults.geminiApiKey,
                    autoPaste: dict["auto_paste"] as? Bool ?? defaults.autoPaste,
                    soundFeedback: dict["sound_feedback"] as? Bool ?? defaults.soundFeedback
                )
            }
            save()
        }

        // Ensure required fields are not empty
        if config.recordHotkey.isEmpty {
            config.recordHotkey = AppConfig.defaultConfig.recordHotkey
        }
        if config.langHotkey.isEmpty {
            config.langHotkey = AppConfig.defaultConfig.langHotkey
        }
    }

    /// The selected engine; unknown values fall back to the default (Gemini).
    var engine: STTEngine {
        STTEngine(rawValue: config.sttEngine) ?? .gemini
    }

    /// `gemini_api_key` from config.json, or else the trimmed contents of `~/.config/gemini_api_key`.
    /// Returns nil when neither has a key. Never log the returned value.
    func resolvedGeminiApiKey() -> String? {
        let fromConfig = config.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromConfig.isEmpty { return fromConfig }
        let keyFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/gemini_api_key")
        guard let contents = try? String(contentsOf: keyFile, encoding: .utf8) else { return nil }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Writes config.json. Returns false (and records `lastSaveError`) when it couldn't be written.
    @discardableResult
    func save() -> Bool {
        let dir = configPath.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            // Atomic: a failed write leaves the previous config.json intact
            try data.write(to: configPath, options: .atomic)
            lastSaveError = nil
            return true
        } catch {
            lastSaveError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func update(_ modify: (inout AppConfig) -> Void) -> Bool {
        modify(&config)
        return save()
    }
}
