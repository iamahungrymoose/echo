import Foundation
import SwiftUI
import AppKit
import Combine
import AVFoundation

///Central observable application state for Project Echo.
///Drives MenuBarExtra, FloatingHUD, and Preferences UI.
@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()
    
 //Core engine dependencies
    public let stateMachine: DictationStateMachine
    public let audioCapture: AudioCapture
    public let systemAudioCapture: any AudioInputSource
    public let secondaryAudioCapture: AudioCapture
    public let outputManager: OutputManager
    
 //MARK: - Published Reactive UI State
    @Published public var currentState: DictationState = .idle
    @Published public var isWaitingForSystemAudio: Bool = false
    @Published public var activeAudioInputMode: AudioInputMode = .microphone
    @Published public var elapsedSeconds: TimeInterval = 0.0
    @Published public var safetyCutoffSeconds: TimeInterval = 180.0
    
 //Real-time audio metering for HUD & Popover waveforms
    @Published public var audioLevelRMS: Float = 0.0
    @Published public var audioLevelPeak: Float = 0.0
    @Published public var waveformBars: [Float] = Array(repeating: 0.15, count: 18)
    
 //Last transcription results
    @Published public var lastTranscript: String = "Ready to transcribe voice notes."
    @Published public var lastWordCount: Int = 0
    @Published public var lastDuration: Double = 0.0
    @Published public var lastOutputMode: OutputMode = .cursorPaste
    @Published public var lastTimestamp: Date? = nil
    
 //Error state & Transparency Alerts
    @Published public var errorMessage: String? = nil
    @Published public var errorDetails: String? = nil
    @Published public var liveTransparencyAlert: String? = nil
    @Published public var liveAudioCapWarning: String? = nil
    @Published public var secondaryMicStatus: String? = nil
    @Published public var isSecondaryMicActive: Bool = false
    public weak var hudController: FloatingHUDController?

    private var primaryMeterLevel: (rms: Float, peak: Float) = (0.0, 0.0)
    private var secondaryMeterLevel: (rms: Float, peak: Float) = (0.0, 0.0)
    private var lastWaveformAdvanceTime: CFTimeInterval = 0.0
    
 //Audio Devices & Hardware telemetry
    @Published public var availableDevices: [AudioInputDevice] = []
    @Published public var selectedDeviceID: String = "default"
    @Published public var hardwareSampleRate: Double = 48000.0
    @Published public var hardwareChannels: Int = 1

 ///Bumped whenever the whisper-models folder may have changed on disk (window
 ///regaining focus, or a completed in-app download) so PreferencesView's
 ///file-existence check for each model re-runs even though the file list itself
 ///isn't otherwise part of any @Published state.
    @Published public var modelAvailabilityTick: Int = 0
 ///Whether WhisperEngine is loaded and ready on Metal GPU.
    @Published public var isEngineLoaded: Bool = false
    @Published public var engineLoadError: String? = nil
    
 //Live Configuration
    @Published public var config: AppConfig
 ///Whether speaker diarization is active for the current/upcoming recording.
    @Published public var isDiarizationActive: Bool
    
    private var recordingTimer: Timer?
    private var diarizationIdleTimer: Timer?
    public static let diarizationIdleEvictionInterval: TimeInterval = 600.0 // 10 minutes
    
 ///Defaults to whatever DictationStateMachine already loaded at startup
 ///(main.swift's one call to AppConfig.load, via configure(with:)) rather than
 ///loading AppConfig from disk a second time here - see DictationStateMachine
 ///.configure(with:)'s doc comment for why. Falls back to AppConfig.default when
 ///nothing has called configure yet (e.g. a test that constructs AppState
 ///directly without going through main), same as DictationStateMachine's own
 ///pre-configure default.
    public init(config: AppConfig = DictationStateMachine.shared.currentConfig) {
        var initialConfig = config
 //Automatically turn off live translation if configured model does not support translation
        if initialConfig.translationEnabled && !WhisperEngine.modelSupportsTranslation(path: initialConfig.modelPath) {
            initialConfig.translationEnabled = false
            initialConfig.save()
        }
        self.config = initialConfig
        _ = initialConfig.resolvedInboxDumpPath
        self.safetyCutoffSeconds = initialConfig.maxRecordSeconds
        self.stateMachine = DictationStateMachine.shared
        self.audioCapture = DictationStateMachine.shared.audioCapture
        self.systemAudioCapture = DictationStateMachine.shared.systemAudioCapture
        self.secondaryAudioCapture = DictationStateMachine.shared.secondaryAudioCapture
        self.activeAudioInputMode = initialConfig.audioInputMode
        self.outputManager = OutputManager.shared
        self.isDiarizationActive = initialConfig.speakerDiarizationDefault
        self.stateMachine.isDiarizationActive = initialConfig.speakerDiarizationDefault
        
        setupEngineBridges()
        refreshAudioDevices()
        LiveStreamingCoordinator.sweepStaleTempAudioFiles()
        if LaunchAtLoginHelper.isAppBundle {
            LaunchAtLoginHelper.sync(enabled: config.launchAtLogin)
        }
        if initialConfig.speakerDiarizationDefault {
            Task {
                try? await self.stateMachine.speakerDiarizer.prepare()
            }
            resetDiarizationIdleTimer()
        }
    }
    
    private func setupEngineBridges() {
 //Bridge DictationStateMachine state changes to AppState
        stateMachine.addStateObserver { [weak self] state in
            DispatchQueue.main.async {
                self?.handleStateTransition(to: state)
            }
        }
        
 //Bridge successful transcriptions to AppState
        stateMachine.addTranscriptionSuccessObserver { [weak self] text, duration, mode in
            DispatchQueue.main.async {
                self?.recordTranscriptionSuccess(text: text, duration: duration, mode: mode)
            }
        }

 //Bridge empty transcriptions to HUD notice
        stateMachine.onEmptyTranscription = { [weak self] in
            DispatchQueue.main.async {
                self?.showHUDNotice("⚠️ Didn't catch any speech")
            }
        }

 //Bridge engine load status to AppState
        self.isEngineLoaded = stateMachine.isEngineLoaded
        stateMachine.onEngineLoadStatusChanged = { [weak self] loaded, errorMsg in
            DispatchQueue.main.async {
                self?.isEngineLoaded = loaded
                self?.engineLoadError = errorMsg
            }
        }
        
 //Bridge real-time amplitude levels to waveform bars from primary (mic/system) and secondary mic sources
        let updatePrimaryAudioLevel: @Sendable (Float, Float) -> Void = { [weak self] rms, peak in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch self.currentState {
                case .recording, .streaming:
                    self.primaryMeterLevel = (rms, peak)
                    let combinedRMS = max(self.primaryMeterLevel.rms, self.secondaryMeterLevel.rms)
                    let combinedPeak = max(self.primaryMeterLevel.peak, self.secondaryMeterLevel.peak)
                    self.pushCombinedAudioLevel(rms: combinedRMS, peak: combinedPeak)
                default:
                    break
                }
            }
        }
        let updateSecondaryAudioLevel: @Sendable (Float, Float) -> Void = { [weak self] rms, peak in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard case .streaming = self.currentState, self.isSecondaryMicActive else { return }
                self.secondaryMeterLevel = (rms, peak)
                let combinedRMS = max(self.primaryMeterLevel.rms, self.secondaryMeterLevel.rms)
                let combinedPeak = max(self.primaryMeterLevel.peak, self.secondaryMeterLevel.peak)
                self.pushCombinedAudioLevel(rms: combinedRMS, peak: combinedPeak)
            }
        }
        audioCapture.onAudioLevel = updatePrimaryAudioLevel
        systemAudioCapture.onAudioLevel = updatePrimaryAudioLevel
        secondaryAudioCapture.onAudioLevel = updateSecondaryAudioLevel

 //Bridge sticky secondary microphone status and active flag from LiveStreamingCoordinator
 //Uses DispatchQueue.main.async (same FIFO queue as stateMachine state observers) so initial
 //status messages posted during .starting cannot be reordered behind state transitions.
        stateMachine.liveCoordinator.onSecondaryMicStatusChanged = { [weak self] status in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.secondaryMicStatus = status
                let active = self.stateMachine.liveCoordinator.isSecondaryMicActive
                self.isSecondaryMicActive = active
                if !active {
                    self.secondaryMeterLevel = (0.0, 0.0)
                }
            }
        }

 //Bridge transparency alerts from LiveStreamingCoordinator
        stateMachine.liveCoordinator.onTransparencyAlert = { [weak self] alert in
            Task { @MainActor [weak self] in
                self?.liveTransparencyAlert = alert
            }
        }

 //Bridge audio cap warnings from LiveStreamingCoordinator
        stateMachine.liveCoordinator.onSessionAudioWarning = { [weak self] in
            Task { @MainActor [weak self] in
                self?.liveAudioCapWarning = "Approaching 4h limit (3:50). Live speaker labels will pause at 4h. Stop & restart to keep live labels."
            }
        }
        stateMachine.liveCoordinator.onSessionAudioCapReached = { [weak self] in
            Task { @MainActor [weak self] in
                self?.liveAudioCapWarning = "4h limit reached. Live speaker labels paused. Recording continues; speaker labels cover the first 4h."
            }
        }

 //Bridge waiting-for-audio notifications from LiveStreamingCoordinator
        stateMachine.liveCoordinator.onWaitingForAudio = { [weak self] in
            Task { @MainActor [weak self] in
                self?.isWaitingForSystemAudio = true
            }
        }
        stateMachine.liveCoordinator.onAudioReceived = { [weak self] in
            Task { @MainActor [weak self] in
                if self?.isWaitingForSystemAudio == true {
                    self?.isWaitingForSystemAudio = false
                }
            }
        }

 //Bridge output delivery fallback notice (e.g. cursor paste falling back to clipboard)
        OutputManager.shared.onDeliveryFallback = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.showHUDNotice(message)
            }
        }

 //Bridge temporary audio deletion failure notice
        stateMachine.liveCoordinator.onTemporaryAudioDeletionFailed = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.showHUDNotice("⚠️ \(message)")
            }
        }

 //Bridge automatic audio source rollback (e.g. System Audio watchdog reverting to Microphone)
        stateMachine.onAudioSourceReverted = { [weak self] mode in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.activeAudioInputMode = mode
                self.isWaitingForSystemAudio = false
                if self.config.audioInputMode != mode {
                    self.updateConfig { $0.audioInputMode = mode }
                }
            }
        }
    }
    
    private func pushCombinedAudioLevel(rms: Float, peak: Float) {
        self.audioLevelRMS = rms
        self.audioLevelPeak = peak

 //Rate-limit waveform bar advancement (~25 Hz / 40ms) so solo mic (2048 frames @ 48kHz = ~42.6ms)
 //never skips frames while dual-source (System + Mic) callbacks stay capped at a smooth visual cadence.
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastWaveformAdvanceTime >= 0.04 else { return }
        lastWaveformAdvanceTime = now

        var bars = self.waveformBars
        bars.removeFirst()
        let normalized = AppState.compandAudioLevel(rms: rms, peak: peak)
        bars.append(normalized)
        self.waveformBars = bars
    }

 ///Computes the visual waveform bar height using a perceptual companding curve.
 ///Maps quiet ambient room noise to baseline 0.15 and conversational speech (RMS 0.005-0.05)
 ///dynamically across [0.15, 1.0] so the waveform visibly animates instead of staying flat yellow.
    nonisolated public static func compandAudioLevel(rms: Float, peak: Float) -> Float {
        let speechEnergy = sqrt(max(0.0, rms)) * 3.5 + peak * 1.2
        return max(0.15, min(1.0, speechEnergy))
    }
    
    private func handleStateTransition(to state: DictationState) {
        self.currentState = state
        
        switch state {
        case .idle:
            stopTimer()
            elapsedSeconds = 0.0
            primaryMeterLevel = (0.0, 0.0)
            secondaryMeterLevel = (0.0, 0.0)
            lastWaveformAdvanceTime = 0.0
            audioLevelRMS = 0.0
            audioLevelPeak = 0.0
            waveformBars = Array(repeating: 0.15, count: 18)
            self.liveTransparencyAlert = nil
            self.liveAudioCapWarning = nil
            self.secondaryMicStatus = nil
            self.isSecondaryMicActive = false
            self.isWaitingForSystemAudio = false
            
 //Revert one-shot diarization override if it differed from default
            if isDiarizationActive != config.speakerDiarizationDefault {
                isDiarizationActive = config.speakerDiarizationDefault
                stateMachine.isDiarizationActive = config.speakerDiarizationDefault
                AppLogger.shared.debug("Reverted one-shot diarization override to default (\(config.speakerDiarizationDefault))", subsystem: "AppState")
            }
            resetDiarizationIdleTimer()
            
        case .recording, .streaming:
            stopDiarizationIdleTimer()
            startTimer()
            self.liveTransparencyAlert = nil
            self.liveAudioCapWarning = nil

        case .starting:
            stopTimer()
            elapsedSeconds = 0.0
            primaryMeterLevel = (0.0, 0.0)
            secondaryMeterLevel = (0.0, 0.0)
            lastWaveformAdvanceTime = 0.0
            audioLevelRMS = 0.0
            audioLevelPeak = 0.0
            waveformBars = Array(repeating: 0.15, count: 18)
            self.liveTransparencyAlert = nil
            self.liveAudioCapWarning = nil
            self.isWaitingForSystemAudio = false

        case .finalizing, .transcribing:
            stopTimer()
            primaryMeterLevel = (0.0, 0.0)
            secondaryMeterLevel = (0.0, 0.0)
            self.isWaitingForSystemAudio = false
            
        case .error(let error):
            stopTimer()
            primaryMeterLevel = (0.0, 0.0)
            secondaryMeterLevel = (0.0, 0.0)
            self.secondaryMicStatus = nil
            self.isSecondaryMicActive = false
            self.isWaitingForSystemAudio = false
            self.errorMessage = "Recording Failed"
            self.errorDetails = error
            AppLogger.shared.error("Entered error state: \(error)", subsystem: "AppState")
        }
    }
    
 //MARK: - Recording Timer
    private func startTimer() {
        recordingTimer?.invalidate()
        elapsedSeconds = 0.0
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.elapsedSeconds += 0.1
            }
        }
    }
    
    private func stopTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }
    
 //MARK: - Public Actions
 //sound cues moved to DictationStateMachine (engine layer).
 //Playing them here, after the state transition already fired, meant the start chime
 //could overlap the first moment of live capture, and cues never fired at all in
 //headless/console mode since AppState/SwiftUI aren't in that path.
    public func toggleRecording(mode: OutputMode? = nil) {
        if config.liveStreamingEnabledByDefault {
            stateMachine.toggleLiveStreaming()
        } else {
            stateMachine.toggle(mode: mode ?? config.defaultOutputMode)
        }
    }

 ///Clears an error banner without starting a new recording of either kind - see
 ///DictationStateMachine.clearError's doc comment.
    public func dismissError() {
        stateMachine.clearError()
    }
    
    public func stopRecording(mode: OutputMode = .clipboardCopy) {
        stateMachine.stopRecording(mode: mode)
    }
    
    public func toggleLiveStreaming() {
        stateMachine.toggleLiveStreaming()
    }
    
    public func startLiveStreaming() {
        stateMachine.startLiveStreaming()
    }
    
    public func stopLiveStreaming() {
        stateMachine.stopLiveStreaming()
    }

    public var isLiveStreaming: Bool {
        switch currentState {
        case .starting, .streaming, .finalizing:
            return true
        default:
            return false
        }
    }

    public var isStartingLive: Bool {
        if case .starting = currentState { return true }
        return false
    }

    public var isFinalizingLive: Bool {
        if case .finalizing = currentState { return true }
        return false
    }

    public var isMultilingualModel: Bool {
        stateMachine.isMultilingual
    }

    public var supportsTranslation: Bool {
        WhisperEngine.modelSupportsTranslation(path: config.modelPath) && stateMachine.supportsTranslation
    }

 ///Hook for unit tests to intercept the model swap prompt without blocking on NSAlert runModal.
 ///Returns true if the swap was accepted, or false if canceled.
    public var promptModelSwapHandler: ((_ targetLabel: String, _ targetPath: String, _ targetLanguage: String) -> Bool)? = nil

    private var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["SWIFT_TESTING"] != nil
            || NSClassFromString("XCTest") != nil
    }

    public func toggleLiveTranslation() {
        if !supportsTranslation && !config.translationEnabled {
            promptTranslationModelSwap()
            return
        }
        updateConfig { $0.translationEnabled.toggle() }
    }

 ///Suggests the appropriate translation-capable model profile and explanatory rationale
 ///based on the user's currently configured model and language.
    nonisolated public static func suggestedTranslationModel(forModelPath path: String, language: String) -> (label: String, path: String, language: String, explanation: String) {
        let currentFilename = URL(fileURLWithPath: path).lastPathComponent
        let isJapanese = language == "ja" || path.lowercased().contains("kotoba")
        let langName: String? = switch language {
        case "ja": "Japanese"
        case "es": "Spanish"
        case "fr": "French"
        case "de": "German"
        case "zh": "Mandarin"
        case "ko": "Korean"
        case "vi": "Vietnamese"
        default: nil
        }
        
        let targetLabel: String
        let targetLanguage: String
        if let langName = langName {
            targetLabel = "Whisper Medium (Live Translation): \(langName)"
            targetLanguage = language
        } else if isJapanese {
            targetLabel = "Whisper Medium (Live Translation): Japanese"
            targetLanguage = "ja"
        } else {
            targetLabel = "Whisper Medium (Live Translation): Auto Detect"
            targetLanguage = language == "en" ? "auto" : language
        }
        
        let targetPath = "~/.config/whisper-models/ggml-medium.bin"
        
        let explanation: String
        if isJapanese {
            if path.lowercased().contains("kotoba") {
                explanation = "Kotoba Whisper v2.0 is specialized for Japanese speech recognition only and does not contain English translation weights."
            } else if path.lowercased().contains("turbo") {
                explanation = "Whisper Large Turbo is optimized purely for transcription speed (its decoder was pruned by OpenAI and cannot translate to English)."
            } else {
                explanation = "The currently selected model (\(currentFilename)) does not support live translation to English."
            }
        } else {
            if path.lowercased().contains(".en") {
                explanation = "The currently selected model (\(currentFilename)) is an English-only model and cannot transcribe foreign speech."
            } else if path.lowercased().contains("turbo") {
                explanation = "Whisper Large Turbo is a speed-distilled transcription model (its decoder was pruned by OpenAI and does not support translation to English)."
            } else {
                explanation = "The currently selected model (\(currentFilename)) does not support live translation to English."
            }
        }
        
        return (targetLabel, targetPath, targetLanguage, explanation)
    }

 ///When the user attempts to enable live translation while using an unsupported model,
 ///this checks the active model and language, explains why it cannot translate,
 ///and suggests the appropriate Whisper Medium profile (e.g. Japanese for Kotoba).
    public func promptTranslationModelSwap() {
        let suggestion = AppState.suggestedTranslationModel(forModelPath: config.modelPath, language: config.language)
 //this used to recompute the same
 //"is this a Japanese-only situation" check that suggestedTranslationModel
 //just did internally. suggestion.language is already "ja" exactly when that
 //check is true (see targetLanguage above), so reuse it instead of re-deriving
 //from config.
        let isJapanese = suggestion.language == "ja"
        
        let accepted: Bool
        if let handler = promptModelSwapHandler {
            accepted = handler(suggestion.label, suggestion.path, suggestion.language)
        } else if isRunningUnderTests {
            AppLogger.shared.info("Test runner active: skipping modal alert for model swap to '\(suggestion.label)'.", subsystem: "AppState")
            accepted = false
        } else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Live Translation Requires Supported Model"
            
            if isJapanese {
                alert.informativeText = "\(suggestion.explanation)\n\nTo transcribe Japanese and simultaneously translate into English, switch to Whisper Medium (ggml-medium.bin) or Whisper Large-v3 (ggml-large-v3.bin)."
                alert.addButton(withTitle: "Switch to Whisper Medium (Japanese)")
            } else if suggestion.language != "auto" {
                let langTitle = suggestion.label.components(separatedBy: ": ").last ?? suggestion.language.uppercased()
                alert.informativeText = "\(suggestion.explanation)\n\nTo transcribe \(langTitle) and simultaneously translate into English, switch to Whisper Medium (\(langTitle)) (ggml-medium.bin) or Whisper Large-v3 (ggml-large-v3.bin)."
                alert.addButton(withTitle: "Switch to Whisper Medium (\(langTitle))")
            } else {
                alert.informativeText = "\(suggestion.explanation)\n\nTo translate foreign speech into English in real time, switch to Whisper Medium (ggml-medium.bin) or Whisper Large-v3 (ggml-large-v3.bin), which support live translation across 99+ languages."
                alert.addButton(withTitle: "Switch to Whisper Medium")
            }
            
            alert.addButton(withTitle: "Cancel")
            
            NSApp.activate(ignoringOtherApps: true)
            accepted = (alert.runModal() == .alertFirstButtonReturn)
        }
        
        guard accepted else { return }
        
        let resolvedPath = NSString(string: suggestion.path).expandingTildeInPath
        if FileManager.default.fileExists(atPath: resolvedPath) {
            updateConfig { cfg in
                cfg.modelPath = suggestion.path
                cfg.language = suggestion.language
                cfg.translationEnabled = true
            }
            AppLogger.shared.info("Switched to '\(suggestion.label)' and enabled live translation.", subsystem: "AppState")
        } else if !isRunningUnderTests {
            promptDownloadForTranslation(label: suggestion.label, path: suggestion.path, language: suggestion.language)
        }
    }

    private func promptDownloadForTranslation(label: String, path: String, language: String) {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Model File Not Downloaded"
        let isLarge = filename.contains("large")
        let modelTitle = isLarge ? "Whisper Large-v3" : "Whisper Medium"
        let modelSize = isLarge ? "~3.1 GB" : "~1.5 GB"
        alert.informativeText = "\(modelTitle) weights (\(filename), \(modelSize)) are not yet installed in your whisper-models folder.\n\nEcho can download them now automatically from Hugging Face, or you can download them manually."
        alert.addButton(withTitle: "Download Now")
        alert.addButton(withTitle: "Reveal Model Folder")
        alert.addButton(withTitle: "Cancel")
        
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        
        switch response {
        case .alertFirstButtonReturn:
            ModelDownloader.shared.download(filename: filename, to: path, label: label) { [weak self] success in
                guard let self = self else { return }
                self.refreshModelAvailability()
                if success {
                    self.updateConfig { cfg in
                        cfg.modelPath = path
                        cfg.language = language
                        cfg.translationEnabled = true
                    }
                    AppLogger.shared.info("Downloaded and switched to '\(label)' with live translation enabled.", subsystem: "AppState")
                } else {
                    let failureAlert = NSAlert()
                    failureAlert.messageText = "Download Failed"
                    failureAlert.informativeText = "Could not download '\(filename)' in-app: \(ModelDownloader.shared.lastErrorMessage ?? "unknown error").\n\nYou can download it manually and place it in ~/.config/whisper-models/."
                    failureAlert.addButton(withTitle: "Open Download Page")
                    failureAlert.addButton(withTitle: "Cancel")
                    if failureAlert.runModal() == .alertFirstButtonReturn {
                        let url = ModelDownloader.manualDownloadURL(filename: filename)
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        case .alertSecondButtonReturn:
            revealModelDirectory()
        default:
            break
        }
    }
    
    public func cancelRecording() {
 //this used to call stateMachine.toggle(mode:), which
 //for.recording always routes through stopAndTranscribe - meaning "Cancel" never
 //actually discarded anything; the audio was still transcribed and delivered
 //moments later despite the UI snapping back to idle. discardRecording is the
 //real no-processing path; the resulting.idle transition reaches this view via
 //the normal stateObserver bridge, so no manual handleStateTransition call here.
        stateMachine.discardRecording()
    }
    
    public func recordTranscriptionSuccess(text: String, duration: Double, mode: OutputMode) {
        self.lastTranscript = text
        self.lastDuration = duration
        self.lastWordCount = text.split { $0.isWhitespace }.count
        self.lastOutputMode = mode
        self.lastTimestamp = Date()
    }
    
    public func refreshAudioDevices() {
        let devices = AudioCapture.availableInputDevices()
        self.availableDevices = devices
        self.hardwareSampleRate = audioCapture.currentHardwareSampleRate
        self.hardwareChannels = audioCapture.currentHardwareChannels
        
        if let current = config.selectedMicDeviceID, devices.contains(where: { $0.id == current }) {
            self.selectedDeviceID = current
        } else if let def = devices.first(where: { $0.isDefault }) {
            self.selectedDeviceID = def.id
        } else {
            self.selectedDeviceID = devices.first?.id ?? "default"
        }
    }
    
    public func selectMicrophone(id: String) {
        self.selectedDeviceID = id
        updateConfig { $0.selectedMicDeviceID = (id == "default" ? nil : id) }
        audioCapture.setInputDevice(uid: config.selectedMicDeviceID)
        secondaryAudioCapture.setInputDevice(uid: config.selectedMicDeviceID)
        self.hardwareSampleRate = audioCapture.currentHardwareSampleRate
 //this update dropped hardwareChannels when it added
 //the log line below, leaving the Hardware Telemetry pane's "Channel
 //Configuration" row showing whichever device was active at launch even after
 //switching to a device with a different channel count (e.g. mono built-in ->
 //stereo external, or back).
        self.hardwareChannels = audioCapture.currentHardwareChannels
        let devName = availableDevices.first(where: { $0.id == id })?.name ?? id
        AppLogger.shared.info("Active microphone switched to '\(devName)' (UID: \(id))", subsystem: "AppState")
    }
    
    public func updateConfig(_ mutate: (inout AppConfig) -> Void) {
        let oldConfig = config
        mutate(&config)
 //Automatically turn off live translation if the configured model does not support it
        if config.translationEnabled && !WhisperEngine.modelSupportsTranslation(path: config.modelPath) {
            config.translationEnabled = false
            AppLogger.shared.info("Live translation automatically disabled: model '\(config.modelPath)' does not support translation.", subsystem: "AppState")
        }
        config.save()
        self.safetyCutoffSeconds = config.maxRecordSeconds
        self.activeAudioInputMode = config.audioInputMode
        self.stateMachine.updateConfig(config)
        if oldConfig.primaryShortcut != config.primaryShortcut || oldConfig.secondaryShortcut != config.secondaryShortcut {
            HotkeyManager.shared.applyConfiguredShortcuts(config)
        }
        if oldConfig.maxRecordSeconds != config.maxRecordSeconds {
            AppLogger.shared.info(String(format: "Safety cutoff updated to %.0fs", config.maxRecordSeconds), subsystem: "AppState")
        }
        if oldConfig.inboxDumpPath != config.inboxDumpPath {
            _ = config.resolvedInboxDumpPath
            AppLogger.shared.info("Inbox dump folder changed to '\(config.inboxDumpPath)'", subsystem: "AppState")
        }
        if oldConfig.hudEnabled != config.hudEnabled {
            AppLogger.shared.info("Floating HUD (Echo Pill) toggled to \(config.hudEnabled)", subsystem: "AppState")
        }
        if oldConfig.soundCuesEnabled != config.soundCuesEnabled {
            AppLogger.shared.info("Audio sound cues toggled to \(config.soundCuesEnabled)", subsystem: "AppState")
        }
        if oldConfig.launchAtLogin != config.launchAtLogin {
            LaunchAtLoginHelper.sync(enabled: config.launchAtLogin)
            AppLogger.shared.info("Launch at login toggled to \(config.launchAtLogin)", subsystem: "AppState")
        }
        if oldConfig.showDockIcon != config.showDockIcon {
            NSApp.setActivationPolicy(config.showDockIcon ? .regular : .accessory)
            if config.showDockIcon {
                AppState.setupApplicationIcon()
            }
            AppLogger.shared.info("Dock icon visibility toggled to \(config.showDockIcon)", subsystem: "AppState")
        }
        if oldConfig.translationEnabled != config.translationEnabled {
            stateMachine.liveCoordinator.setTranslationEnabled(config.translationEnabled)
            AppLogger.shared.info("Live translation toggled to \(config.translationEnabled)", subsystem: "AppState")
        }
        if oldConfig.speakerDiarizationDefault != config.speakerDiarizationDefault {
            isDiarizationActive = config.speakerDiarizationDefault
            stateMachine.isDiarizationActive = config.speakerDiarizationDefault
            if config.speakerDiarizationDefault {
                Task {
                    try? await self.stateMachine.speakerDiarizer.prepare()
                }
            }
            resetDiarizationIdleTimer()
            AppLogger.shared.info("Speaker diarization default toggled to \(config.speakerDiarizationDefault)", subsystem: "AppState")
        }
    }
    
 ///Toggles speaker diarization for the current / upcoming recording session (menu bar quick override).
    public func toggleDiarizationActive() {
        isDiarizationActive.toggle()
        stateMachine.isDiarizationActive = isDiarizationActive
        AppLogger.shared.info("Speaker diarization toggled to \(isDiarizationActive) (session override)", subsystem: "AppState")
        resetDiarizationIdleTimer()
    }
    
 ///Updates the persistent speaker diarization default in Preferences.
    public func setSpeakerDiarizationDefault(_ enabled: Bool) {
        updateConfig { $0.speakerDiarizationDefault = enabled }
    }
    
 ///Starts or resets the 10-minute inactivity timer that unloads CoreML diarization models.
    public func resetDiarizationIdleTimer() {
        stopDiarizationIdleTimer()
        guard config.speakerDiarizationDefault || isDiarizationActive else { return }
        
        diarizationIdleTimer = Timer.scheduledTimer(withTimeInterval: Self.diarizationIdleEvictionInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.currentState == .idle {
                    let wasPrepared = await self.stateMachine.speakerDiarizer.isPrepared
                    if wasPrepared {
                        await self.stateMachine.speakerDiarizer.unload()
                        self.showHUDNotice("ℹ️ Diarization models unloaded after 10m idle to conserve RAM. (Will reload seamlessly on next recording.)")
                        AppLogger.shared.info("Diarization models unloaded after 10m idle to conserve RAM", subsystem: "Diarization")
                    }
                }
            }
        }
    }
    
 ///Stops any active diarization idle eviction timer.
    public func stopDiarizationIdleTimer() {
        diarizationIdleTimer?.invalidate()
        diarizationIdleTimer = nil
    }
    
 ///Configures the application and Dock tile icon from bundle assets or module resources
    public static func setupApplicationIcon() {
        let app = NSApplication.shared
        if let image = NSImage(named: NSImage.Name("AppIcon")), image.isValid {
            app.applicationIconImage = image
            app.dockTile.display()
            return
        }
        if let moduleURL = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: moduleURL), image.isValid {
            app.applicationIconImage = image
            app.dockTile.display()
            return
        }
        let possiblePaths = [
            "Design/AppIcon/AppIcon.icns",
            "../Design/AppIcon/AppIcon.icns",
            "../../Design/AppIcon/AppIcon.icns"
        ]
        for path in possiblePaths {
            if FileManager.default.fileExists(atPath: path),
               let image = NSImage(contentsOfFile: path), image.isValid {
                app.applicationIconImage = image
                app.dockTile.display()
                return
            }
        }
    }
    
    public func toggleKeepMenuOpen() {
        updateConfig { $0.keepMenuOpen.toggle() }
    }
    
 //MARK: - Audio Input Mode

    public var audioInputMode: AudioInputMode {
        config.audioInputMode
    }

 ///stateMachine.switchAudioInputSource used to be `throws`
 ///and could block this call - i.e. whatever thread called setAudioInputMode, typically
 ///the main thread from a HUD button tap - for up to 5s when switching to System Audio
 ///mid-session. It's now completion-based; see its doc comment. `updateConfig` and
 ///`activeAudioInputMode` are @Published/main-thread-facing, so the completion hops to the
 ///main queue before touching them.
    public func setAudioInputMode(_ mode: AudioInputMode) {
        stateMachine.switchAudioInputSource(to: mode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success:
                    self.updateConfig { $0.audioInputMode = mode }
                    self.activeAudioInputMode = mode
                case .failure(let error):
                    AppLogger.shared.error("Failed to switch audio input source to \(mode): \(error.localizedDescription)", subsystem: "AppState")
                }
            }
        }
    }

    public func toggleAudioInputMode() {
        let newMode: AudioInputMode = (config.audioInputMode == .microphone) ? .systemAudio : .microphone
        setAudioInputMode(newMode)
    }

    public func setIncludeMicrophoneInSystemAudio(_ enabled: Bool) {
        updateConfig { $0.includeMicrophoneInSystemAudio = enabled }
        AppLogger.shared.info("Include Microphone in System Audio toggled to \(enabled)", subsystem: "AppState")
        if enabled && AVAudioApplication.shared.recordPermission == .undetermined {
            Task {
                _ = await AudioCapture.requestMicrophonePermission()
            }
        }
    }

 //MARK: - Clipboard Buffer
    @discardableResult
    public func copyLastTranscriptToClipboard() -> Bool {
 //lastTranscript's own default is a non-empty
 //placeholder string ("Ready to transcribe voice notes."), so `!isEmpty` alone
 //doesn't mean a real transcript exists yet - calling this before any
 //transcription completes would silently copy the placeholder text and report
 //success. The MenuBarView "Copy to Clipboard" button already gates on
 //`lastTimestamp != nil` before showing itself, but this method's own
 //precondition should match that (not rely on every caller re-deriving it), so
 //a future call site (a hotkey, the CLI, a test) can't hit the same gap.
        guard lastTimestamp != nil, !lastTranscript.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let success = pasteboard.setString(lastTranscript, forType: .string)
        if success {
            AppLogger.shared.info("Copied last transcript to system clipboard buffer (\(lastTranscript.count) chars)", subsystem: "AppState")
        } else {
            AppLogger.shared.error("Failed to copy last transcript to NSPasteboard", subsystem: "AppState")
        }
        return success
    }
    
 //MARK: - Open Logs & Folders
 //transcripts.log and activity.log are both security-sensitive (0o600,
 //owner-only) files whose creation and permissions are owned entirely by
 //TranscriptSafetyLog and AppLogger respectively - those singletons enforce
 //0o600 on every init, whether the file is new or already exists. Routing
 //through their `.fileURL` (rather than reconstructing the path here and
 //creating the file ourselves, as this used to do) guarantees the file is
 //never touched with anything but the owner's permissions, and removes a
 //second place that had to independently know each log's location.
    public func openTranscriptLog() {
        NSWorkspace.shared.open(TranscriptSafetyLog.shared.fileURL)
    }
    
    public func openActivityLog() {
        NSWorkspace.shared.open(AppLogger.shared.fileURL)
    }

    public func openLogsFolder() {
 //Directory creation is handled by TranscriptSafetyLog/AppLogger's own
 //init (both create "Library/Logs/ProjectEcho" if missing); accessing
 //.fileURL above already guarantees it exists here.
        let folderURL = TranscriptSafetyLog.shared.fileURL.deletingLastPathComponent()
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folderURL.path)
    }

 ///Reveals the folder configured for live streaming sessions and audio archives in Finder.
    public func openSessionsFolder() {
        let folderURL = URL(fileURLWithPath: config.resolvedInboxDumpPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folderURL.path)
    }
    
 ///Reveals config.json in Finder inside ~/Library/Application Support/ProjectEcho.
 ///Ensures directory and file exist before revealing.
    public func revealConfigFile() {
        let fileURL = AppConfig.defaultConfigFileURL
        let folderURL = AppConfig.defaultConfigDirectoryURL
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            config.save(to: fileURL)
        }
        NSWorkspace.shared.selectFile(fileURL.path, inFileViewerRootedAtPath: folderURL.path)
    }
    
 ///Builds the activity-log + crash-report zip (DiagnosticsExporter) and reveals
 ///it in Finder on success, or surfaces the failure via NSAlert. Deliberately
 ///synchronous/blocking - this is a rare, explicit user action (not a hot path)
 ///and ditto over a few small log/crash files is fast.
    public func exportDiagnostics() {
        do {
            let zipURL = try DiagnosticsExporter.export()
            NSWorkspace.shared.selectFile(zipURL.path, inFileViewerRootedAtPath: zipURL.deletingLastPathComponent().path)
            AppLogger.shared.info("Exported diagnostics bundle to \(zipURL.path)", subsystem: "AppState")
        } catch {
            AppLogger.shared.error("Failed to export diagnostics", subsystem: "AppState", error: error)
            let alert = NSAlert()
            alert.messageText = "Couldn't Export Diagnostics"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }
    
    public func revealModelDirectory() {
        let dir = NSString(string: config.modelPath).expandingTildeInPath
        let url = URL(fileURLWithPath: dir).deletingLastPathComponent()
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
    }

 ///Call after anything that might have changed which model files exist on disk
 ///(Preferences regaining focus, a completed in-app download) so the Model &
 ///Language dropdown's "(Not Downloaded)" labeling reflects reality.
    public func refreshModelAvailability() {
        modelAvailabilityTick += 1
        isEngineLoaded = stateMachine.isEngineLoaded
    }
    
 ///Resets all configuration settings to factory defaults (AppConfig.default) and persists to disk.
    public func resetConfigToDefaults() {
        updateConfig { $0 = AppConfig.default }
        AppLogger.shared.info("All settings reset to factory defaults", subsystem: "AppState")
    }

 ///Displays a transient notice toast in the floating HUD overlay.
    public func showHUDNotice(_ message: String) {
        hudController?.showToastNotice(message)
    }

 ///Reloads the Whisper engine using the current configuration.
    public func reloadEngine() {
        stateMachine.reloadEngine()
    }

 ///Retries loading the engine for the current configuration, clearing any cached failed model path.
    public func retryEngineLoad(config: AppConfig? = nil) {
        stateMachine.retryEngineLoad(config: config)
    }
}
