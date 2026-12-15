import Foundation

///Neural Engine encoder offload preference.
public enum NeuralEnginePreference: String, Codable, Sendable, CaseIterable {
    case off = "off"
    case auto = "auto"

    public var displayName: String {
        switch self {
        case .off:
            return "GPU Only (Metal)"
        case .auto:
            return "Auto (Neural Engine + GPU)"
        }
    }
}

//MARK: - Allow-Listed Application Configuration
///Strictly validated schema for Echo configuration.
///Disallows arbitrary shell commands, code execution, or unauthorized paths.
public struct AppConfig: Codable, Sendable {
    public var primaryShortcut: String
    public var secondaryShortcut: String
    public var modelPath: String
    public var maxRecordSeconds: Double
    public var inboxDumpPath: String
    public var debug: Bool
 ///Language code passed to whisper.cpp (e.g. "en", "es", "ja"), or "auto" to let
 ///whisper.cpp detect it from the audio itself. The default
 ///`ggml-large-v3-turbo.bin` model is multilingual and supports fast inference across 99+ languages.
    public var language: String
    public var selectedMicDeviceID: String?
    public var soundCuesEnabled: Bool
    public var launchAtLogin: Bool
    public var hudEnabled: Bool
 ///Controls whether the Menu Bar popover window stays open on screen (pinned)
 ///by default, or auto-hides when clicking outside.
    public var keepMenuOpen: Bool
 ///Default output destination for primary recording shortcut and manual triggers
    public var defaultOutputMode: OutputMode
 ///Whether user has completed initial onboarding wizard on first launch
    public var hasCompletedOnboarding: Bool
 ///Whether Echo also shows a Dock icon in addition to the menu bar item.
 ///Default true (as of 2026-09-11): user requested Dock icon enabled by default so Echo is
 ///readily visible and switchable from the macOS Dock. Clicking the Dock icon reopens
 ///the menu bar popover (see DaemonLifecycle.applicationShouldHandleReopen).
    public var showDockIcon: Bool
 ///Opt-in Audio Vault: whether to save all live dictation recordings to date-partitioned storage (FR-40).
    public var archiveAudioRecordings: Bool
 ///Audio archive format: uncompressed "wav" (PCM, ~115MB/hr, crash-safe: default) or compressed "m4a"
 ///(AAC hardware, ~28MB/hr, NOT crash-safe: confirmed 2026-09-12 that a SIGKILL/crash mid-recording leaves the
 ///MPEG-4 container unfinalized and unplayable, whereas a truncated WAV still plays fine).
    public var audioArchiveFormat: String
 ///When true, the primary hotkey (and its menu-bar equivalent) starts/stops a
 ///Continuous Live Streaming session instead of a regular push-to-toggle dictation
 ///. Preference sets the default; the dedicated
 ///"Live Stream" menu item remains available either way as quick, explicit access.
    public var liveStreamingEnabledByDefault: Bool
 ///When true, live speech in foreign languages is translated in real-time to English
 ///via Whisper's native decoding translation on Metal GPU.
    public var translationEnabled: Bool
 ///Target language code for translation (default "en").
    public var translationTargetLanguage: String
 ///Audio input mode:.microphone (default) or.systemAudio loopback via a Core Audio process tap (Milestone 6.2, R6).
    public var audioInputMode: AudioInputMode
 ///When true and audioInputMode == .systemAudio, Meeting Mode also captures the selected microphone as a separate "You" track.
    public var includeMicrophoneInSystemAudio: Bool
 ///Neural Engine (Core ML) encoder offload preference.
    public var neuralEngineEncoder: NeuralEnginePreference
 ///Whether speaker diarization (NVIDIA Nemotron 3) is enabled by default for recordings (Milestone 12).
    public var speakerDiarizationDefault: Bool
 ///What the secondary hotkey does when idle. Defaults to the old fixed behavior (inbox note).
    public var secondaryAction: HotkeyAction

 ///What the primary hotkey does when idle. Stored as the two older settings
 ///(`liveStreamingEnabledByDefault`, `defaultOutputMode`) so existing configs need no migration.
    public var primaryAction: HotkeyAction {
        get { liveStreamingEnabledByDefault ? .meetingMode : HotkeyAction(outputMode: defaultOutputMode) }
        set {
            if let mode = newValue.outputMode {
                liveStreamingEnabledByDefault = false
                defaultOutputMode = mode
            } else {
                liveStreamingEnabledByDefault = true
            }
        }
    }

 //MARK: - Version & Build Identity
    public static let appVersion = "1.0.2"
    public static var fullVersionString: String {
        "Version \(appVersion)"
    }
    
 ///Preset inbox dump folder paths in display order: Documents, Downloads, Temp.
    public static let presetInboxDumpPaths: [String] = [
        "~/Documents/Echo",
        "~/Downloads/Echo",
        "~/Temp/Echo"
    ]
    
    public static let `default` = AppConfig(
        primaryShortcut: "Command+Shift+D",
        secondaryShortcut: "Command+Shift+G",
        modelPath: "~/.config/whisper-models/ggml-large-v3-turbo.bin",
        maxRecordSeconds: 180.0, // 3 minutes per FR-4
        inboxDumpPath: "~/Documents/Echo",
        debug: false,
        language: "en",
        selectedMicDeviceID: nil,
        soundCuesEnabled: true,
        launchAtLogin: false,
        hudEnabled: true,
        keepMenuOpen: false,
        defaultOutputMode: .cursorPaste,
        hasCompletedOnboarding: false,
        showDockIcon: true,
        archiveAudioRecordings: false,
        audioArchiveFormat: "wav",
        liveStreamingEnabledByDefault: false,
        translationEnabled: false,
        translationTargetLanguage: "en",
        audioInputMode: .microphone,
        includeMicrophoneInSystemAudio: false,
        neuralEngineEncoder: .off,
        speakerDiarizationDefault: false
    )
    
    public init(
        primaryShortcut: String,
        secondaryShortcut: String,
        modelPath: String,
        maxRecordSeconds: Double,
        inboxDumpPath: String,
        debug: Bool,
        language: String = "en",
        selectedMicDeviceID: String? = nil,
        soundCuesEnabled: Bool = true,
        launchAtLogin: Bool = false,
        hudEnabled: Bool = true,
        keepMenuOpen: Bool = false,
        defaultOutputMode: OutputMode = .cursorPaste,
        hasCompletedOnboarding: Bool = false,
        showDockIcon: Bool = true,
        archiveAudioRecordings: Bool = false,
        audioArchiveFormat: String = "wav",
        liveStreamingEnabledByDefault: Bool = false,
        translationEnabled: Bool = false,
        translationTargetLanguage: String = "en",
        audioInputMode: AudioInputMode = .microphone,
        includeMicrophoneInSystemAudio: Bool = false,
        neuralEngineEncoder: NeuralEnginePreference = .off,
        speakerDiarizationDefault: Bool = false,
        secondaryAction: HotkeyAction = .meetingMode
    ) {
        self.primaryShortcut = primaryShortcut
        self.secondaryShortcut = secondaryShortcut
        self.modelPath = modelPath
 //Clamp safety cutoff to [10.0, 600.0] per
        self.maxRecordSeconds = min(max(maxRecordSeconds, 10.0), 600.0)
        self.inboxDumpPath = inboxDumpPath
        self.debug = debug
        self.language = AppConfig.sanitizedLanguage(language)
        self.selectedMicDeviceID = selectedMicDeviceID
        self.soundCuesEnabled = soundCuesEnabled
        self.launchAtLogin = launchAtLogin
        self.hudEnabled = hudEnabled
        self.keepMenuOpen = keepMenuOpen
        self.defaultOutputMode = defaultOutputMode
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.showDockIcon = showDockIcon
        self.archiveAudioRecordings = archiveAudioRecordings
        self.audioArchiveFormat = (audioArchiveFormat.lowercased() == "m4a") ? "m4a" : "wav"
        self.liveStreamingEnabledByDefault = liveStreamingEnabledByDefault
        self.translationEnabled = translationEnabled
        self.translationTargetLanguage = translationTargetLanguage
        self.audioInputMode = audioInputMode
        self.includeMicrophoneInSystemAudio = includeMicrophoneInSystemAudio
        self.neuralEngineEncoder = neuralEngineEncoder
        self.speakerDiarizationDefault = speakerDiarizationDefault
        self.secondaryAction = secondaryAction
    }
    
 ///Determines whether a shortcut configuration string represents an active hotkey
 ///binding or an unbound/disabled state (empty string, "none", "disabled").
    public static func isShortcutBound(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !trimmed.isEmpty && trimmed != "none" && trimmed != "disabled"
    }
    
    public var isPrimaryShortcutBound: Bool {
        AppConfig.isShortcutBound(primaryShortcut)
    }
    
    public var isSecondaryShortcutBound: Bool {
        AppConfig.isShortcutBound(secondaryShortcut)
    }
    
 ///FR-34 requires this whole schema to reject malformed values rather than pass them
 ///through unchecked. `language` ends up as a raw C string handed to whisper.cpp
 ///(WhisperEngine.transcribe), so constrain it to "auto" or a short lowercase-letter
 ///code (e.g. "en", "es", "ja") instead of trusting arbitrary config-file text verbatim.
    private static func sanitizedLanguage(_ raw: String) -> String {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if candidate == "auto" {
            return candidate
        }
        let isValidCode = candidate.count >= 2 && candidate.count <= 3
            && candidate.allSatisfy { $0.isASCII && $0.isLetter }
        if isValidCode {
            return candidate
        }
        AppLogger.shared.warn("Ignoring malformed language \"\(raw)\" in config, falling back to \"en\"", subsystem: "AppConfig")
        return "en"
    }
    

    enum CodingKeys: String, CodingKey {
        case primaryShortcut, secondaryShortcut, modelPath, maxRecordSeconds
        case inboxDumpPath, debug, language
        case selectedMicDeviceID, soundCuesEnabled, launchAtLogin, hudEnabled
        case keepMenuOpen, defaultOutputMode, hasCompletedOnboarding, showDockIcon
        case archiveAudioRecordings, audioArchiveFormat
        case liveStreamingEnabledByDefault
        case translationEnabled, translationTargetLanguage
        case audioInputMode, includeMicrophoneInSystemAudio
        case neuralEngineEncoder
        case speakerDiarizationDefault
        case secondaryAction
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.default
        primaryShortcut = AppConfig.sanitizedShortcut(
            try container.decodeIfPresent(String.self, forKey: .primaryShortcut) ?? d.primaryShortcut,
            fallback: d.primaryShortcut)
        secondaryShortcut = AppConfig.sanitizedShortcut(
            try container.decodeIfPresent(String.self, forKey: .secondaryShortcut) ?? d.secondaryShortcut,
            fallback: d.secondaryShortcut)
        modelPath = try container.decodeIfPresent(String.self, forKey: .modelPath) ?? d.modelPath
        maxRecordSeconds = try container.decodeIfPresent(Double.self, forKey: .maxRecordSeconds) ?? d.maxRecordSeconds
        inboxDumpPath = try container.decodeIfPresent(String.self, forKey: .inboxDumpPath) ?? d.inboxDumpPath
        debug = try container.decodeIfPresent(Bool.self, forKey: .debug) ?? d.debug
        language = AppConfig.sanitizedLanguage(try container.decodeIfPresent(String.self, forKey: .language) ?? d.language)
        selectedMicDeviceID = try container.decodeIfPresent(String.self, forKey: .selectedMicDeviceID) ?? d.selectedMicDeviceID
        soundCuesEnabled = try container.decodeIfPresent(Bool.self, forKey: .soundCuesEnabled) ?? d.soundCuesEnabled
        launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        hudEnabled = try container.decodeIfPresent(Bool.self, forKey: .hudEnabled) ?? d.hudEnabled
        keepMenuOpen = try container.decodeIfPresent(Bool.self, forKey: .keepMenuOpen) ?? d.keepMenuOpen
        defaultOutputMode = try container.decodeIfPresent(OutputMode.self, forKey: .defaultOutputMode) ?? d.defaultOutputMode
        hasCompletedOnboarding = try container.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? d.hasCompletedOnboarding
        showDockIcon = try container.decodeIfPresent(Bool.self, forKey: .showDockIcon) ?? d.showDockIcon
        archiveAudioRecordings = try container.decodeIfPresent(Bool.self, forKey: .archiveAudioRecordings) ?? d.archiveAudioRecordings
        let rawFormat = try container.decodeIfPresent(String.self, forKey: .audioArchiveFormat) ?? d.audioArchiveFormat
        audioArchiveFormat = (rawFormat.lowercased() == "m4a") ? "m4a" : "wav"
        liveStreamingEnabledByDefault = try container.decodeIfPresent(Bool.self, forKey: .liveStreamingEnabledByDefault) ?? d.liveStreamingEnabledByDefault
        translationEnabled = try container.decodeIfPresent(Bool.self, forKey: .translationEnabled) ?? d.translationEnabled
        translationTargetLanguage = try container.decodeIfPresent(String.self, forKey: .translationTargetLanguage) ?? d.translationTargetLanguage
        audioInputMode = try container.decodeIfPresent(AudioInputMode.self, forKey: .audioInputMode) ?? d.audioInputMode
        includeMicrophoneInSystemAudio = try container.decodeIfPresent(Bool.self, forKey: .includeMicrophoneInSystemAudio) ?? d.includeMicrophoneInSystemAudio
        neuralEngineEncoder = try container.decodeIfPresent(NeuralEnginePreference.self, forKey: .neuralEngineEncoder) ?? d.neuralEngineEncoder
        speakerDiarizationDefault = try container.decodeIfPresent(Bool.self, forKey: .speakerDiarizationDefault) ?? d.speakerDiarizationDefault
        secondaryAction = try container.decodeIfPresent(HotkeyAction.self, forKey: .secondaryAction) ?? .inboxNote // legacy configs without secondaryAction default to inbox-note
    }

 ///A saved shortcut that macOS reserves (Cmd+Q and friends) would steal that key from
 ///every app, so it falls back to the default instead of being registered (bug B5).
    static func sanitizedShortcut(_ raw: String, fallback: String) -> String {
        guard let spec = HotkeySpec.parse(raw), spec.isReserved else { return raw }
        AppLogger.shared.warn("Ignoring reserved shortcut \"\(raw)\" in config, falling back to \"\(fallback)\"", subsystem: "AppConfig")
        return fallback
    }

 ///Resolves tilde paths to absolute user directory
    public var resolvedModelPath: String {
        return NSString(string: modelPath).expandingTildeInPath
    }
    
    public var resolvedInboxDumpPath: String {
        let expanded = NSString(string: inboxDumpPath).expandingTildeInPath
        if !FileManager.default.fileExists(atPath: expanded) {
            try? FileManager.default.createDirectory(atPath: expanded, withIntermediateDirectories: true, attributes: nil)
        }
        return expanded
    }
    
 ///Canonical directory containing the user's config file (~/Library/Application Support/ProjectEcho).
    public static var defaultConfigDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ProjectEcho", isDirectory: true)
    }
    
 ///Canonical on-disk location of the user's config file.
    public static var defaultConfigFileURL: URL {
        defaultConfigDirectoryURL.appendingPathComponent("config.json")
    }

 ///Loads configuration from disk or returns default
    public static func load(from url: URL? = nil) -> AppConfig {
        let configURL: URL
        if let url = url {
            configURL = url
        } else {
            let appSupportDir = defaultConfigDirectoryURL
            try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: nil)
            configURL = defaultConfigFileURL
        }
        
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            let defaultConfig = AppConfig.default
            defaultConfig.save(to: configURL)
            return defaultConfig
        }
        
        do {
            let data = try Data(contentsOf: configURL)
            let decoder = JSONDecoder()
            let loaded = try decoder.decode(AppConfig.self, from: data)
 //Enforce clamped cutoff + language sanitization even on values that came
 //straight off disk (decode alone doesn't run the memberwise init's checks).
            var validated = loaded
            validated.maxRecordSeconds = min(max(loaded.maxRecordSeconds, 10.0), 600.0)
            validated.language = AppConfig.sanitizedLanguage(loaded.language)
            AppLogger.shared.info("Loaded configuration from \(configURL.path)", subsystem: "AppConfig")
            return validated
        } catch {
            AppLogger.shared.warn("Failed to parse config file at \(configURL.path), falling back to defaults: \(error.localizedDescription)", subsystem: "AppConfig")
            return AppConfig.default
        }
    }
    
 ///Saves current configuration to disk
    public func save(to url: URL? = nil) {
        let targetURL: URL
        if let url = url {
            targetURL = url
        } else {
            let appSupportDir = AppConfig.defaultConfigDirectoryURL
            try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: nil)
            targetURL = AppConfig.defaultConfigFileURL
        }
        
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(self)
            try data.write(to: targetURL, options: .atomic)
            AppLogger.shared.debug("Saved configuration to \(targetURL.path)", subsystem: "AppConfig")
        } catch {
            AppLogger.shared.error("Failed to save config to \(targetURL.path)", subsystem: "AppConfig", error: error)
        }
    }
    
 //MARK: - Setup Profiles (Onboarding Archetypes)
    
 ///Applies an onboarding archetype setup profile to this configuration.
    public mutating func apply(profile: SetupProfile) {
 //Every profile: primary hotkey dictates at the cursor, secondary starts Meeting Mode.
        primaryAction = .pasteAtCursor
        secondaryAction = .meetingMode
        switch profile {
        case .everydayDictation:
            audioInputMode = .microphone
            includeMicrophoneInSystemAudio = false
            translationEnabled = false
            archiveAudioRecordings = false
            maxRecordSeconds = 300.0
            hudEnabled = true
            speakerDiarizationDefault = false
        case .lawyer:
            audioInputMode = .microphone
            includeMicrophoneInSystemAudio = false
            archiveAudioRecordings = true
            audioArchiveFormat = "wav"
            inboxDumpPath = "~/Documents/Echo"
            translationEnabled = false
            hudEnabled = true
            speakerDiarizationDefault = true
        case .videoTranslator:
            audioInputMode = .systemAudio
            includeMicrophoneInSystemAudio = false
            translationEnabled = true
            translationTargetLanguage = "en"
            archiveAudioRecordings = false
            hudEnabled = true
            speakerDiarizationDefault = false
        }
    }
}

//MARK: - Setup Profiles Enum

///Standardized setup profiles for first-run onboarding and quick reconfiguration.
public enum SetupProfile: String, CaseIterable, Identifiable, Sendable {
    case everydayDictation = "Everyday Dictation"
    case lawyer = "Legal & Deposition"
    case videoTranslator = "Video & Media Translator"
    
    public var id: String { rawValue }
}

//MARK: - Shared Path Helpers
///PreferencesView and OnboardingView each had
///their own copy of "expand this model path's ~ and check it exists on disk" - same
///one-line check, two names. Shared here since both need it for the same reason
///(deciding whether a preset's weights are already downloaded).
extension FileManager {
    func fileExists(atTildePath path: String) -> Bool {
        fileExists(atPath: NSString(string: path).expandingTildeInPath)
    }
}
