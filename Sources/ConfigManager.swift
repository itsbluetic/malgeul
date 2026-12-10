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
    /// Optional ISO-8601 datetime: until then, Soniox recordings also stream to Gemini Live in the
    /// background and only log its result (shadow measurement). Absent (nil) keys are not written.
    var geminiShadowUntil: String?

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
        case geminiShadowUntil = "gemini_shadow_until"
    }

    static let defaultConfig = AppConfig(
        recordHotkey: "ctrl+alt",
        langHotkey: "alt+l",
        language: "ko",
        model: "mlx-community/whisper-large-v3-turbo",
        sttEngine: STTEngine.soniox.rawValue,
        sonioxApiKey: "",
        geminiApiKey: "",
        autoPaste: true,
        soundFeedback: true
    )
}

extension AppConfig {
    /// Same as the synthesized decoder, except `gemini_shadow_until` of the wrong type decodes as nil
    /// instead of failing the whole decode (which would rewrite config.json through the migration path).
    /// In an extension so the memberwise initializer stays available.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        recordHotkey = try container.decode(String.self, forKey: .recordHotkey)
        langHotkey = try container.decode(String.self, forKey: .langHotkey)
        language = try container.decode(String.self, forKey: .language)
        model = try container.decode(String.self, forKey: .model)
        sttEngine = try container.decode(String.self, forKey: .sttEngine)
        sonioxApiKey = try container.decode(String.self, forKey: .sonioxApiKey)
        geminiApiKey = try container.decode(String.self, forKey: .geminiApiKey)
        autoPaste = try container.decode(Bool.self, forKey: .autoPaste)
        soundFeedback = try container.decode(Bool.self, forKey: .soundFeedback)
        geminiShadowUntil = (try? container.decodeIfPresent(String.self, forKey: .geminiShadowUntil)) ?? nil
    }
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
                    soundFeedback: dict["sound_feedback"] as? Bool ?? defaults.soundFeedback,
                    geminiShadowUntil: dict["gemini_shadow_until"] as? String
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

    /// The selected engine; unknown values fall back to the default (Soniox).
    var engine: STTEngine {
        STTEngine(rawValue: config.sttEngine) ?? .soniox
    }

    /// Whether `gemini_shadow_until` is a valid ISO-8601 datetime later than `now`.
    /// Absent, unparsable or past values mean off.
    func isGeminiShadowActive(now: Date = Date()) -> Bool {
        // No trimming: the exact string must be a valid timestamp
        guard let raw = config.geminiShadowUntil, let until = Self.parseStrictISO8601(raw) else { return false }
        return now < until
    }

    /// Strict `YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM)`: the whole string must match and every component must
    /// be a real calendar value (no Feb 30 / 24:00 rollover, no surrounding text or whitespace).
    /// Fractional seconds are kept. Returns nil for anything else.
    static func parseStrictISO8601(_ raw: String) -> Date? {
        let pattern = #"^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]{1,9})?(?:(Z)|([+-])([0-9]{2}):([0-9]{2}))$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.range.location == 0, match.range.length == (raw as NSString).length else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: raw).map { String(raw[$0]) }
        }
        func number(_ index: Int) -> Int? { group(index).flatMap { Int($0) } }
        guard let year = number(1), let month = number(2), let day = number(3),
              let hour = number(4), let minute = number(5), let second = number(6) else { return nil }

        // Group 7 is the fraction, 8 the "Z", 9–11 the ±HH:MM offset
        var offsetSeconds = 0
        if group(8) == nil {
            guard let sign = group(9), let offsetHours = number(10), let offsetMinutes = number(11),
                  offsetHours <= 14, offsetMinutes < 60 else { return nil }
            offsetSeconds = (sign == "-" ? -1 : 1) * (offsetHours * 3600 + offsetMinutes * 60)
        }
        guard let timeZone = TimeZone(secondsFromGMT: offsetSeconds) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = DateComponents(
            calendar: calendar, timeZone: timeZone,
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        )
        guard components.isValidDate(in: calendar), let whole = calendar.date(from: components) else { return nil }
        let fraction = group(7).flatMap { Double("0" + $0) } ?? 0
        return whole.addingTimeInterval(fraction)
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
