import Foundation
import AppKit
import AVFoundation

//MARK: - Application State Representation
public enum DictationState: Equatable {
    case idle
    case recording(mode: OutputMode, startedAt: Date)
    case starting(mode: AudioInputMode, startedAt: Date)
    case streaming(sessionId: String, startedAt: Date)
    case finalizing(sessionId: String, startedAt: Date)
    case transcribing(mode: OutputMode)
    case error(String)
    
    public var description: String {
        switch self {
        case .idle:
            return "idle"
        case .recording(let mode, let startedAt):
            return "recording (\(mode.rawValue), started: \(ISO8601DateFormatter().string(from: startedAt)))"
        case .starting(let mode, let startedAt):
            return "starting (\(mode.rawValue), started: \(ISO8601DateFormatter().string(from: startedAt)))"
        case .streaming(let sessionId, let startedAt):
            return "streaming (\(sessionId), started: \(ISO8601DateFormatter().string(from: startedAt)))"
        case .finalizing(let sessionId, let startedAt):
            return "finalizing (\(sessionId), started: \(ISO8601DateFormatter().string(from: startedAt)))"
        case .transcribing(let mode):
            return "transcribing (\(mode.rawValue))"
        case .error(let reason):
            return "error: \(reason)"
        }
    }
}

//MARK: - Central Dictation State Machine
///Coordinates audio recording, duration safety cutoff, GPU transcription, and output delivery.
public final class DictationStateMachine {
    public static let shared = DictationStateMachine()
    
    private(set) public var currentState: DictationState = .idle {
        didSet {
            AppLogger.shared.debug("State transition: \(oldValue.description) -> \(currentState.description)", subsystem: "StateMachine")
            CrashDetector.shared.updateLastState(currentState.description)
 //this didSet runs while `stateLock` is held (every
 //caller that mutates currentState does so inside a locked region). Calling
 //the UI-facing callback synchronously here means any future observer that
 //reads currentState or calls toggle/startRecording etc. from inside its
 //own handler would deadlock against this same NSLock (which isn't
 //reentrant) - a real trap waiting for SwiftUI bindings, which is
 //exactly the kind of consumer this callback exists for. Dispatching async
 //onto main breaks that hazard and also matches where a UI update belongs.
            let state = currentState
            DispatchQueue.main.async { [weak self] in
                self?.onStateChanged?(state)
                self?.stateObservers.forEach { $0(state) }
            }
        }
    }
    
    public var onStateChanged: ((DictationState) -> Void)?
    public var onTranscriptionSuccess: ((String, Double, OutputMode) -> Void)?
    
    private var stateObservers: [(DictationState) -> Void] = []
    private var transcriptionSuccessObservers: [(String, Double, OutputMode) -> Void] = []
    
    public func addStateObserver(_ observer: @escaping (DictationState) -> Void) {
        stateObservers.append(observer)
    }
    
    public func addTranscriptionSuccessObserver(_ observer: @escaping (String, Double, OutputMode) -> Void) {
        transcriptionSuccessObservers.append(observer)
    }
    
    public let audioCapture: AudioCapture
    public let systemAudioCapture: any AudioInputSource
    public let secondaryAudioCapture: AudioCapture
    private let primaryMicSource: any AudioInputSource
    private let secondaryMicSource: any AudioInputSource
    public let liveCoordinator: LiveStreamingCoordinator
    private var whisperEngine: (any WhisperTranscribing)?
    public var speakerDiarizer: any SpeakerDiarizing = SpeakerDiarizer()

    internal var checkMicPermission: @Sendable () -> AVAudioApplication.recordPermission = {
        AVAudioApplication.shared.recordPermission
    }
    internal var requestMicPermission: @Sendable () async -> Bool = {
        await AudioCapture.requestMicrophonePermission()
    }
    public var isDiarizationActive: Bool = false {
        didSet {
            liveCoordinator.setDiarizationActive(isDiarizationActive)
        }
    }
    public var onEmptyTranscription: (() -> Void)?
    internal var _isEngineLoaded: Bool = false
    internal var isEngineLoadInFlight: Bool = false
    internal var lastFailedModelPath: String? = nil

    public var isMultilingual: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return whisperEngine?.isMultilingual ?? false
    }

    public var isEngineLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isEngineLoaded
    }

    public var onEngineLoadStatusChanged: ((Bool, String?) -> Void)?
    public var supportsTranslation: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let engine = whisperEngine {
            return engine.supportsTranslation
        }
        return WhisperEngine.modelSupportsTranslation(path: appConfig.resolvedModelPath)
    }
    private var appConfig: AppConfig = AppConfig.default
    
    internal let stateLock = NSLock()
    private let processingQueue = DispatchQueue(label: "com.projectecho.Echo.ProcessingQueue", qos: .userInitiated)
    
    private var lastToggleTime: Date = Date.distantPast
    private var safetyCutoffItem: DispatchWorkItem?

 ///True while an async live-streaming start is in flight -
 ///i.e. liveCoordinator.startStreaming's completion hasn't fired yet. currentState is
 ///.starting for that whole window. isLiveStartPending is what prevents a second
 ///startLiveStreaming from racing in during that window, since currentState alone is
 ///mutated outside stateLock's hold in a couple of spots below and shouldn't be trusted
 ///as the sole signal that "a start is happening."
    internal var isLiveStartPending: Bool = false

 ///What should happen once the in-flight start's completion fires, set by whichever call
 ///interrupted it while isLiveStartPending was true. Replaces a pair of bools
 ///(isLiveStartCancelled + a switch-target) with one enum so the
 ///two things that can interrupt a pending start - an explicit stop/discard/shutdown, and a
 ///switchAudioInputSource call - can't race each other into an inconsistent state:.stop
 ///always overrides a queued.restart (set unconditionally by every stop-family site, so a
 ///Stop that arrives after a switch was queued still wins), but a switch call never
 ///downgrades an already-queued.stop back into a.restart (see switchAudioInputSource).
 ///Checked and reset to.none when the pending start's completion fires.
    internal enum PendingStartOutcome: Equatable {
        case none
 ///User asked to stop/discard/shut down while the start was still setting up. Answers
 ///the original proposal's "cancellation semantics" question: cancel immediately
 ///rather than waiting for.streaming.
        case stop
 ///switchAudioInputSource was called while the start was still setting up. Once the
 ///cancelled start's completion resolves, startLiveStreaming is called again - by then
 ///appConfig.audioInputMode already reflects the new mode (set synchronously in
 ///switchAudioInputSource), so the restart naturally picks it up.
        case restart(AudioInputMode)
    }
    internal var pendingStartOutcome: PendingStartOutcome = .none
    
 ///Set by updateConfig when a model change arrives while currentState is
 ///.recording or.transcribing, and applied by transitionToIdle once the
 ///in-flight job actually finishes using whisperEngine. Needed because
 ///stopAndTranscribe reads self.whisperEngine on processingQueue WITHOUT
 ///stateLock (see its doc comment) - swapping (and freeing the GPU context of)
 ///the engine while that read/transcribe is in flight is a real race with
 ///whisper.cpp's C API, not just a UI hiccup.
    internal var pendingModelPath: String?
    
    public var onAudioSourceReverted: (@Sendable (AudioInputMode) -> Void)?

    internal init(
        audioCapture: AudioCapture = AudioCapture(),
        systemAudioCapture: (any AudioInputSource)? = nil,
        secondaryAudioCapture: AudioCapture = AudioCapture(),
        primaryMicSourceOverride: (any AudioInputSource)? = nil,
        secondaryMicSourceOverride: (any AudioInputSource)? = nil,
        liveCoordinator: LiveStreamingCoordinator = .shared
    ) {
        self.audioCapture = audioCapture
        self.systemAudioCapture = systemAudioCapture ?? AudioInputSourceFactory.makeSystemAudioSource()
        self.secondaryAudioCapture = secondaryAudioCapture
        self.primaryMicSource = primaryMicSourceOverride ?? audioCapture
        self.secondaryMicSource = secondaryMicSourceOverride ?? secondaryAudioCapture
        self.liveCoordinator = liveCoordinator

        liveCoordinator.speakerDiarizer = speakerDiarizer
        liveCoordinator.onSessionAutoStopped = { [weak self] _ in
            self?.transitionToIdle()
        }
        liveCoordinator.onAudioSourceReverted = { [weak self] mode in
            guard let self = self else { return }
            self.stateLock.lock()
            self.appConfig.audioInputMode = mode
            let callback = self.onAudioSourceReverted
            self.stateLock.unlock()
            callback?(mode)
        }
        liveCoordinator.onStreamingError = { [weak self] error in
            guard let self = self else { return }
            let msg = error.localizedDescription
            AppLogger.shared.error("Live streaming terminated with error: \(msg)", subsystem: "StateMachine", error: error)
            self.stateLock.lock()
            self.currentState = .error(msg)
            self.stateLock.unlock()
        }
    }

    internal func setEngineForTesting(_ engine: (any WhisperTranscribing)?, config: AppConfig? = nil) {
        stateLock.lock()
        self.whisperEngine = engine
        self._isEngineLoaded = (engine != nil)
        if let config = config {
            self.appConfig = config
        }
        stateLock.unlock()
    }

    private func applySelectedMicrophoneDevice(_ uid: String?) {
        if audioCapture.currentDeviceUID != uid {
            audioCapture.setInputDevice(uid: uid)
        }
        if secondaryAudioCapture.currentDeviceUID != uid {
            secondaryAudioCapture.setInputDevice(uid: uid)
        }
    }
    
 ///Thread-safe read of the currently active config. AppState (and anything else
 ///that needs "whatever config we started up with") should pull from here rather
 ///than loading AppConfig from disk a second time - see the architecture note
 ///below on why this replaced syncInitialConfig.
    public var currentConfig: AppConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return appConfig
    }
    
 ///Configures the engine with settings and pre-warms WhisperEngine on Metal GPU.
 ///
 ///this used to be the only writer of
 ///appConfig at startup, while AppState separately called AppConfig.load again
 ///in its own init's default parameter - two independent disk reads of the same
 ///file, reconciled after the fact by a since-removed syncInitialConfig. Now
 ///there's exactly one load (main.swift, here) and AppState.init defaults to
 ///reading it back via currentConfig instead of loading its own copy - nothing
 ///left to reconcile. Locking this assignment (previously unguarded, safe only
 ///by accident of running single-threaded pre-run-loop) is what makes currentConfig
 ///an honest "safe from any thread" contract rather than one that happens to hold
 ///today only because of call-order timing.
    public func configure(with config: AppConfig) throws {
        stateLock.lock()
        self.appConfig = config
        self._isEngineLoaded = false
        self.isEngineLoadInFlight = false
        self.lastFailedModelPath = nil
        stateLock.unlock()

        applySelectedMicrophoneDevice(config.selectedMicDeviceID)
        
        let resolvedPath = config.resolvedModelPath
        guard FileManager.default.fileExists(atPath: resolvedPath) else {
            AppLogger.shared.warn("Model file not found at '\(resolvedPath)'. WhisperEngine initialization deferred until model download.", subsystem: "StateMachine")
            onEngineLoadStatusChanged?(false, nil)
            return
        }
        AppLogger.shared.info("Initializing WhisperEngine with model: \(resolvedPath)", subsystem: "StateMachine")
        
        do {
            let useCoreML = (config.neuralEngineEncoder == .auto)
            let engine = try WhisperEngine(modelPath: resolvedPath, useGPU: true, useCoreML: useCoreML)
            stateLock.lock()
            self.whisperEngine = engine
            self._isEngineLoaded = true
            self.isEngineLoadInFlight = false
            self.lastFailedModelPath = nil
            stateLock.unlock()
            AppLogger.shared.info("WhisperEngine successfully loaded on Metal GPU [CoreML active: \(engine.isCoreMLActive)].", subsystem: "StateMachine")
            onEngineLoadStatusChanged?(true, nil)
        } catch {
            stateLock.lock()
            self.whisperEngine = nil
            self._isEngineLoaded = false
            self.isEngineLoadInFlight = false
            self.lastFailedModelPath = resolvedPath
            stateLock.unlock()
            AppLogger.shared.error("Failed to initialize WhisperEngine at \(resolvedPath)", subsystem: "StateMachine", error: error)
            onEngineLoadStatusChanged?(false, error.localizedDescription)
            throw error
        }
    }
    
 ///Handles a toggle request from either Primary (paste) or Secondary (inbox dump) hotkey.
    public func toggle(mode: OutputMode) {
        stateLock.lock()
        defer { stateLock.unlock() }
        
        let now = Date()
        let debounceInterval = now.timeIntervalSince(lastToggleTime)
        guard debounceInterval >= 0.400 else {
            AppLogger.shared.debug("Debounce: ignoring toggle within \(String(format: "%.3f", debounceInterval))s.", subsystem: "StateMachine")
            return
        }
        lastToggleTime = now
        
        switch currentState {
        case .idle:
            startRecording(mode: mode)
            
        case .recording(let currentMode, _):
 //Stop recording regardless of which hotkey triggered the stop
            stopAndTranscribe(mode: currentMode)
            
        case .streaming:
            stopLiveStreamingLocked()

        case .starting:
            AppLogger.shared.info("Cancelling in-flight live streaming start on toggleRecording request.", subsystem: "StateMachine")
            stopLiveStreamingLocked()

        case .finalizing:
            AppLogger.shared.warn("Toggle ignored: engine is currently finalizing previous live streaming session.", subsystem: "StateMachine")
            
        case .transcribing:
            AppLogger.shared.warn("Toggle ignored: engine is currently transcribing audio.", subsystem: "StateMachine")
            
        case .error:
            AppLogger.shared.warn("Resetting error state to idle on user toggle.", subsystem: "StateMachine")
            currentState = .idle
            startRecording(mode: mode)
        }
    }
    
 //MARK: - Recording Actions
    
    private func startRecording(mode: OutputMode) {
 //1. Permission checks
        guard checkMicPermission() == .granted else {
            let msg = "Microphone access is not granted. Please check System Settings."
            AppLogger.shared.error(msg, subsystem: "StateMachine")
            currentState = .error(msg)
            return
        }
        
        if mode == .cursorPaste {
            _ = TextInsertion.checkAccessibilityPermission(prompt: false)
        }
        
        if audioCapture.currentDeviceUID != appConfig.selectedMicDeviceID {
            audioCapture.setInputDevice(uid: appConfig.selectedMicDeviceID)
        }
        
 //play the start cue from the engine layer, before
 //capture begins, rather than from AppState after the state transition fires.
 //NSSound.play returns immediately (playback is inherently async), but doing
 //this here - ahead of audioCapture.startRecording - avoids the chime bleeding
 //into the first moment of the recording, and it means cues also work in
 //headless/console mode (FR-33), since AppState/SwiftUI aren't in this path.
        playStartCueIfEnabled()
        
 //2. Start audio capture
        do {
            try audioCapture.startRecording()
            let startTime = Date()
            currentState = .recording(mode: mode, startedAt: startTime)
            AppLogger.shared.info("Started audio recording [mode: \(mode.rawValue)].", subsystem: "StateMachine")
            
 //3. Schedule safety cutoff timer
            scheduleSafetyCutoff(mode: mode, duration: appConfig.maxRecordSeconds)
        } catch {
            let msg = "Failed to start audio capture: \(error.localizedDescription)"
            AppLogger.shared.error(msg, subsystem: "StateMachine", error: error)
            currentState = .error(msg)
        }
    }
    
    private func scheduleSafetyCutoff(mode: OutputMode, duration: Double) {
        safetyCutoffItem?.cancel()
        
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            
            if case .recording(let currentMode, _) = self.currentState {
                AppLogger.shared.warn("Safety cutoff reached (\(duration)s). Auto-stopping recording per FR-4.", subsystem: "StateMachine")
                self.stopAndTranscribe(mode: currentMode)
            }
        }
        
        safetyCutoffItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }
    
    private func stopAndTranscribe(mode: OutputMode) {
 //Cancel safety timer if active
        safetyCutoffItem?.cancel()
        safetyCutoffItem = nil
        
        playStopCueIfEnabled()
        currentState = .transcribing(mode: mode)
 //this used to log "Stopped recording.
 //Transitioning to transcription..." here with no duration (duration isn't
 //known until the buffer is flushed on processingQueue below), then a
 //*separate* "Processing X.XXs audio (...)" line a moment later carried the
 //actual duration. Two lines, neither one clearly the "session ended, it was
 //this long" line author wanted at a glance. Merged into one line, logged at the
 //point duration actually becomes known, so a reader scanning activity.log
 //sees exactly one line per dictation that says how long it ran.
        AppLogger.shared.debug("Stop requested [mode: \(mode.rawValue)]; flushing audio buffer.", subsystem: "StateMachine")
        
        processingQueue.async { [weak self] in
            guard let self = self else { return }
            
 //1. Fetch captured float samples from RAM
            let samples = self.audioCapture.stopRecording()
            let stats = AudioCapture.computeAudioStatistics(samples)
            
            guard samples.count > 0, stats.duration >= 0.3 else {
                AppLogger.shared.warn("Audio duration too short (\(String(format: "%.2f", stats.duration))s); skipping transcription.", subsystem: "StateMachine")
                self.transitionToIdle()
                return
            }
            
            AppLogger.shared.info(String(format: "Recording stopped after %.2fs (RMS: %.4f, Peak: %.4f, Samples: %d) - starting transcription on Metal GPU.", stats.duration, stats.rms, stats.peak, samples.count), subsystem: "StateMachine")
            
 //2. Transcribe using WhisperEngine
            guard let engine = self.whisperEngine else {
                AppLogger.shared.error("WhisperEngine instance unavailable during transcription.", subsystem: "StateMachine")
                self.transitionToIdle()
                return
            }
            
            let modelFilename = URL(fileURLWithPath: engine.modelPath).lastPathComponent
            let isMulti = engine.isMultilingual
            AppLogger.shared.info("Transcribing audio with model '\(modelFilename)' [Target Language: \(self.appConfig.language), Multilingual: \(isMulti)]", subsystem: "StateMachine")
            if !isMulti && self.appConfig.language != "en" {
                AppLogger.shared.warn("Active model '\(modelFilename)' is English-only (.en). Language '\(self.appConfig.language)' cannot be recognized by this model.", subsystem: "StateMachine")
            }
            
            let startTime = CFAbsoluteTimeGetCurrent()

            do {
 //Push-to-talk dictation is one voice, so it never labels speakers
 //.
 //Diarization is Meeting Mode only. Dictation runs unconstrained without prompt conditioning.
                let segments = try engine.transcribeSegments(
                    samples: samples,
                    initialPrompt: nil,
                    language: self.appConfig.language
                )
                
                let transcribedText = TranscriptFormatter.format(segments: segments)
                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                let rtf = elapsed / stats.duration
                let detected = engine.detectedLanguage ?? self.appConfig.language
                
                let trimmed = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    AppLogger.shared.info("Transcription produced no speech; notifying user", subsystem: "StateMachine")
                    DispatchQueue.main.async { [weak self] in
                        self?.onEmptyTranscription?()
                    }
                }
                
 //this line used to end with
 //`Output: "\(transcribedText)"` - logging the full verbatim dictated
 //text into activity.log on every transcription. That defeats the
 //point of transcripts.log being the one deliberately-isolated place
 //for dictated content (author wants activity.log safe to bundle into a
 //crash-report export without also shipping someone's private
 //dictation). Word count is enough to confirm transcription produced
 //output; the actual text stays in transcripts.log only.
                let wordCount = transcribedText.split { $0.isWhitespace }.count
                AppLogger.shared.info(String(format: "Transcribed in %.3fs (RTF: %.3fx, >%.1fx real-time) [Detected Language: %@, Words: %d]", elapsed, rtf, 1.0 / max(rtf, 0.001), detected, wordCount), subsystem: "StateMachine")
                
 //3. Clear emergency buffer on successful transcription
                AudioCapture.clearEmergencyBuffer()
                
 //4. Deliver output
                OutputManager.shared.deliver(
                    text: transcribedText,
                    mode: mode,
                    duration: stats.duration,
                    rtf: rtf,
                    config: self.appConfig
                )
                
                let textCopy = transcribedText
                let durationVal = stats.duration
                DispatchQueue.main.async { [weak self] in
                    self?.onTranscriptionSuccess?(textCopy, durationVal, mode)
                    self?.transcriptionSuccessObservers.forEach { $0(textCopy, durationVal, mode) }
                }
            } catch {
                AppLogger.shared.error("Transcription failed", subsystem: "StateMachine", error: error)
            }
            
            self.transitionToIdle()
        }
    }
    
    public func updateConfig(_ config: AppConfig) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let oldConfig = self.appConfig
        self.appConfig = config

 //1. Check if model or hardware acceleration changed, or engine missing when model file exists
        let modelChanged = (oldConfig.resolvedModelPath != config.resolvedModelPath)
        let accelChanged = (oldConfig.neuralEngineEncoder != config.neuralEngineEncoder)
        if modelChanged {
            self.lastFailedModelPath = nil
        }
        let engineMissing = (!self._isEngineLoaded && !self.isEngineLoadInFlight && FileManager.default.fileExists(atPath: config.resolvedModelPath) && config.resolvedModelPath != self.lastFailedModelPath)
        if modelChanged || accelChanged || engineMissing {
            let newPath = config.resolvedModelPath
            let oldFilename = URL(fileURLWithPath: oldConfig.resolvedModelPath).lastPathComponent
            let newFilename = URL(fileURLWithPath: newPath).lastPathComponent
            if engineMissing && !modelChanged {
                AppLogger.shared.info("Engine missing and model file present: initializing '\(newFilename)'", subsystem: "StateMachine")
            } else if modelChanged {
                AppLogger.shared.info("Model change requested: '\(oldFilename)' -> '\(newFilename)'", subsystem: "StateMachine")
            } else {
                AppLogger.shared.info("Hardware acceleration preference change requested: '\(oldConfig.neuralEngineEncoder.displayName)' -> '\(config.neuralEngineEncoder.displayName)'", subsystem: "StateMachine")
            }

 //currentState alone no longer proves the engine is
 //safe to swap - it stays.idle for the whole async window while a live-streaming
 //start is in flight (isLiveStartPending), and that in-flight session already
 //captured a reference to whichever WhisperEngine was current at call time. Freeing
 //that engine's Metal context here (via swapEngine) while the session is still
 //wiring itself up would be exactly the kind of out-from-under-in-flight-work race
 //this whole deferred-swap mechanism exists to prevent.
            let mustDefer: Bool
            switch currentState {
            case .recording, .transcribing, .streaming, .starting, .finalizing:
                mustDefer = true
            case .idle, .error:
                mustDefer = isLiveStartPending || isEngineLoadInFlight
            }
            if mustDefer {
 //author't free/replace the engine out from under in-flight operations or concurrent loads
                pendingModelPath = newPath
                if isEngineLoadInFlight {
                    AppLogger.shared.warn("Engine load already in flight: model change to '\(newFilename)' queued in pendingModelPath.", subsystem: "StateMachine")
                } else {
                    AppLogger.shared.warn("Engine reload to '\(newFilename)' deferred until current recording/streaming finishes.", subsystem: "StateMachine")
                }
            } else {
                pendingModelPath = nil
                swapEngine(toPath: newPath, newFilename: newFilename)
            }
        }

 //2. Check if language changed
        if oldConfig.language != config.language {
            AppLogger.shared.info("Transcription language updated: '\(oldConfig.language)' -> '\(config.language)'", subsystem: "StateMachine")
        }

 //3. Apply selected microphone device if changed (AudioCapture ignores while actively capturing)
        if oldConfig.selectedMicDeviceID != config.selectedMicDeviceID {
            applySelectedMicrophoneDevice(config.selectedMicDeviceID)
        }
    }
    
 ///Loads `path` as the active WhisperEngine on processingQueue, releasing whatever was loaded
 ///before. Serializing model context deallocation and creation on processingQueue guarantees
 ///that the previous Metal context is cleanly synchronized and freed before the new one is initialized,
 ///preventing Metal residency/buffer corruption and eliminating UI-thread hangs on large weights.
 ///
 ///Callers (updateConfig directly, or applyPendingModelSwapLocked) must only
 ///reach this once currentState is provably.idle/.error - the same invariant the
 ///pre-async version of this function enforced by mutating whisperEngine
 ///synchronously under stateLock. Now that the actual free/alloc happens inside
 ///processingQueue.async, that invariant matters for a different reason: it's what
 ///guarantees this closure is enqueued no later than any subsequent
 ///stopAndTranscribe closure for a new recording, so the serial queue's FIFO
 ///order - not stateLock - is what keeps this from ever running concurrently with
 ///stopAndTranscribe's lock-free read of whisperEngine.
 ///Restoring this contract - the doc comment previously describing it was
 ///dropped when this function became async.
 ///
 ///oldFilename is deliberately computed from self.whisperEngine *inside* this
 ///closure, not passed in by the caller: applyPendingModelSwapLocked can run on
 ///the main thread (via discardRecording), and reading whisperEngine there while
 ///an earlier swapEngine closure might still be running on processingQueue would
 ///itself be exactly the kind of unsynchronized concurrent access this whole
 ///mechanism exists to prevent. Reading it here instead, already inside the serial
 ///queue, is safe.
    private func swapEngine(toPath path: String, newFilename: String) {
        guard !isEngineLoadInFlight else {
            pendingModelPath = path
            AppLogger.shared.warn("Engine load already in flight: model change to '\(newFilename)' queued in pendingModelPath.", subsystem: "StateMachine")
            return
        }

        guard FileManager.default.fileExists(atPath: path) else {
 //Deliberately doesn't name the "previous model" here (unlike the log
 //line inside the closure below) - this guard runs on the caller's
 //thread before the processingQueue.async dispatch, and the caller can
 //be the main thread (discardRecording); reading whisperEngine here
 //would be the same unsynchronized-read-vs-async-write race this
 //function's doc comment exists to prevent.
            AppLogger.shared.error("Model file does not exist on disk at: \(path). Keeping the currently loaded model.", subsystem: "StateMachine")
            self.lastFailedModelPath = path
            self.onEngineLoadStatusChanged?(self._isEngineLoaded, "Model file does not exist on disk")
            return
        }

        isEngineLoadInFlight = true
        _isEngineLoaded = false

        processingQueue.async { [weak self] in
            guard let self = self else { return }

 //1. Cleanly deallocate previous Metal GPU context and buffers first
            if let oldEngine = self.whisperEngine {
                let oldFilename = URL(fileURLWithPath: oldEngine.modelPath).lastPathComponent
                AppLogger.shared.info("Releasing previous model '\(oldFilename)' Metal context before loading new model.", subsystem: "StateMachine")
                oldEngine.freeContext()
                self.stateLock.lock()
                self.whisperEngine = nil
                self._isEngineLoaded = false
                self.stateLock.unlock()
            }

 //2. Initialize new model on Metal GPU with Core ML preference
            var loadSuccess = false
            var loadError: String?
            do {
                let useCoreML = (self.appConfig.neuralEngineEncoder == .auto)
                let newEngine = try WhisperEngine(modelPath: path, useGPU: true, useCoreML: useCoreML)
                self.stateLock.lock()
                self.whisperEngine = newEngine
                self._isEngineLoaded = true
                self.isEngineLoadInFlight = false
                self.lastFailedModelPath = nil
                loadSuccess = true
                self.stateLock.unlock()
                AppLogger.shared.info("Successfully loaded new model '\(newFilename)' on Metal GPU [Multilingual: \(newEngine.isMultilingual), CoreML active: \(newEngine.isCoreMLActive)]", subsystem: "StateMachine")
            } catch {
                self.stateLock.lock()
                self.whisperEngine = nil
                self._isEngineLoaded = false
                self.isEngineLoadInFlight = false
                self.lastFailedModelPath = path
                loadSuccess = false
                loadError = error.localizedDescription
                self.stateLock.unlock()
                AppLogger.shared.error("Failed to load model '\(newFilename)' at \(path)", subsystem: "StateMachine", error: error)
            }

            self.onEngineLoadStatusChanged?(loadSuccess, loadError)

 //3. If another model load was queued while this one was in flight, apply it now
            self.stateLock.lock()
            if self.pendingModelPath != nil {
                let mustDefer: Bool
                switch self.currentState {
                case .recording, .transcribing, .streaming, .starting, .finalizing:
                    mustDefer = true
                case .idle, .error:
                    mustDefer = self.isLiveStartPending
                }
                if !mustDefer {
                    self.applyPendingModelSwapLocked()
                }
            }
            self.stateLock.unlock()
        }
    }

 ///Reloads WhisperEngine with the current AppConfig settings (e.g. when hardware acceleration changes).
    public func reloadEngine() {
        stateLock.lock()
        defer { stateLock.unlock() }
        let path = appConfig.resolvedModelPath
        let filename = URL(fileURLWithPath: path).lastPathComponent
        lastFailedModelPath = nil

        let mustDefer: Bool
        switch currentState {
        case .recording, .transcribing, .streaming, .starting, .finalizing:
            mustDefer = true
        case .idle, .error:
            mustDefer = isLiveStartPending || isEngineLoadInFlight
        }
        if mustDefer {
            pendingModelPath = path
            if isEngineLoadInFlight {
                AppLogger.shared.warn("Engine reload to '\(filename)' queued in pendingModelPath: load already in flight.", subsystem: "StateMachine")
            } else {
                AppLogger.shared.warn("Engine reload deferred until current recording/streaming finishes.", subsystem: "StateMachine")
            }
        } else {
            pendingModelPath = nil
            swapEngine(toPath: path, newFilename: filename)
        }
    }

 ///Retries loading the engine for the current configuration or an updated configuration,
 ///clearing any cached failed model path.
    public func retryEngineLoad(config: AppConfig? = nil) {
        stateLock.lock()
        if let config = config {
            self.appConfig = config
        }
        self.lastFailedModelPath = nil
        stateLock.unlock()
        reloadEngine()
    }
    
 ///Stops capture and initiates transcription, delivering output to the specified mode
 ///(e.g..clipboardCopy when triggered from a UI button, or preserving currentMode if nil).
    public func stopRecording(mode: OutputMode? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        
        guard case .recording(let currentMode, _) = currentState else {
            AppLogger.shared.debug("stopRecording() called while not recording; ignoring.", subsystem: "StateMachine")
            return
        }
        stopAndTranscribe(mode: mode ?? currentMode)
    }
    
 //MARK: - Continuous Live Streaming Actions

 ///this used to hold stateLock for its entire body, including
 ///the call into liveCoordinator.startStreaming - which could block for up to 5s when
 ///starting System Audio (the Core Audio process tap's async setup). Called from the
 ///main thread via a hotkey, that froze the whole app - not just live streaming - for up
 ///to 5s, and held stateLock the whole time, freezing every other DSM entry point too. Now
 ///stateLock is released before the (now non-blocking) call into liveCoordinator, and
 ///isLiveStartPending/pendingStartOutcome (declared above) stand in for currentState
 ///during the async window. See AudioInputSource.startStreaming's doc comment for the
 ///full chain this depends on.
    public func startLiveStreaming() {
        stateLock.lock()

        guard !isLiveStartPending else {
            stateLock.unlock()
            AppLogger.shared.debug("startLiveStreaming() ignored: a start is already in flight.", subsystem: "StateMachine")
            return
        }

        if appConfig.audioInputMode == .microphone {
            guard checkMicPermission() == .granted else {
                let msg = "Microphone access is not granted. Please check System Settings."
                AppLogger.shared.error(msg, subsystem: "StateMachine")
                currentState = .error(msg)
                stateLock.unlock()
                return
            }
        }

        guard let engine = whisperEngine else {
            let msg = "WhisperEngine is not initialized or model is not downloaded yet."
            AppLogger.shared.error(msg, subsystem: "StateMachine")
            currentState = .error(msg)
            stateLock.unlock()
            return
        }

        let configSnapshot = appConfig
        let effectiveMode = configSnapshot.audioInputMode
        let diarizeActive = self.isDiarizationActive
        let diarizer = self.speakerDiarizer
        let wantsSecondaryMic = (effectiveMode == .systemAudio && configSnapshot.includeMicrophoneInSystemAudio)

        isLiveStartPending = true
        pendingStartOutcome = .none
        currentState = .starting(mode: effectiveMode, startedAt: Date())

        if wantsSecondaryMic {
            let perm = checkMicPermission()
            switch perm {
            case .granted:
                playStartCueIfEnabled()
                stateLock.unlock()
                beginLiveCoordinatorStart(
                    configSnapshot: configSnapshot,
                    engine: engine,
                    diarizeActive: diarizeActive,
                    diarizer: diarizer,
                    secondaryMic: secondaryMicSource,
                    initialMicStatus: nil
                )
                return

            case .denied:
                playStartCueIfEnabled()
                stateLock.unlock()
                beginLiveCoordinatorStart(
                    configSnapshot: configSnapshot,
                    engine: engine,
                    diarizeActive: diarizeActive,
                    diarizer: diarizer,
                    secondaryMic: nil,
                    initialMicStatus: "Microphone permission denied - recording System Audio only."
                )
                return

            case .undetermined:
                let requestPermission = self.requestMicPermission
                stateLock.unlock()
                Task { [weak self] in
                    let granted = await requestPermission()
                    guard let self = self else { return }

                    let interruptedOutcome: PendingStartOutcome? = self.stateLock.withLock {
                        let outcome = self.pendingStartOutcome
                        switch outcome {
                        case .stop, .restart:
                            self.isLiveStartPending = false
                            self.pendingStartOutcome = .none
                            self.currentState = .idle
                            self.applyPendingModelSwapLocked()
                            return outcome
                        case .none:
                            self.playStartCueIfEnabled()
                            return nil
                        }
                    }

                    if let outcome = interruptedOutcome {
                        if case .restart = outcome {
                            self.startLiveStreaming()
                        }
                        return
                    }

                    let secSource: (any AudioInputSource)? = granted ? self.secondaryMicSource : nil
                    let micStatus: String? = granted ? nil : "Microphone permission not granted - recording System Audio only."
                    self.beginLiveCoordinatorStart(
                        configSnapshot: configSnapshot,
                        engine: engine,
                        diarizeActive: diarizeActive,
                        diarizer: diarizer,
                        secondaryMic: secSource,
                        initialMicStatus: micStatus
                    )
                }
                return

            @unknown default:
                playStartCueIfEnabled()
                stateLock.unlock()
                beginLiveCoordinatorStart(
                    configSnapshot: configSnapshot,
                    engine: engine,
                    diarizeActive: diarizeActive,
                    diarizer: diarizer,
                    secondaryMic: nil,
                    initialMicStatus: "Microphone permission denied - recording System Audio only."
                )
                return
            }
        }

        playStartCueIfEnabled()
        stateLock.unlock()
        beginLiveCoordinatorStart(
            configSnapshot: configSnapshot,
            engine: engine,
            diarizeActive: diarizeActive,
            diarizer: diarizer,
            secondaryMic: nil,
            initialMicStatus: nil
        )
    }

    private func beginLiveCoordinatorStart(
        configSnapshot: AppConfig,
        engine: any WhisperTranscribing,
        diarizeActive: Bool,
        diarizer: any SpeakerDiarizing,
        secondaryMic: (any AudioInputSource)?,
        initialMicStatus: String?
    ) {
        applySelectedMicrophoneDevice(configSnapshot.selectedMicDeviceID)
        let source: any AudioInputSource = (configSnapshot.audioInputMode == .systemAudio) ? systemAudioCapture : primaryMicSource

        liveCoordinator.startStreaming(
            config: configSnapshot,
            engine: engine,
            audioSource: source,
            secondaryMicSource: secondaryMic,
            initialMicStatus: initialMicStatus,
            isDiarizationActive: diarizeActive,
            diarizer: diarizer
        ) { [weak self] result in
            guard let self = self else { return }

            self.stateLock.lock()
            self.isLiveStartPending = false
            let outcome = self.pendingStartOutcome
            self.pendingStartOutcome = .none
            self.stateLock.unlock()

            func settleInterruptedStart() {
                self.stateLock.lock()
                self.currentState = .idle
                self.applyPendingModelSwapLocked()
                self.stateLock.unlock()
            }

            switch result {
            case .success(let sessionInfo):
                switch outcome {
                case .stop, .restart:
                    AppLogger.shared.info("Live streaming start completed after being interrupted; stopping immediately.", subsystem: "StateMachine")
                    _ = self.liveCoordinator.stopStreaming()
                    settleInterruptedStart()
                    if case .restart = outcome {
                        self.startLiveStreaming()
                    }
                    return
                case .none:
                    break
                }
                self.stateLock.lock()
                self.currentState = .streaming(sessionId: sessionInfo.sessionId, startedAt: sessionInfo.startDate)
                self.stateLock.unlock()
                AppLogger.shared.info("Started continuous live streaming session: \(sessionInfo.sessionId) [Source: \(configSnapshot.audioInputMode.displayName)]", subsystem: "StateMachine")

            case .failure(let error):
                switch outcome {
                case .stop, .restart:
                    AppLogger.shared.debug("Live streaming start failed after being interrupted; ignoring.", subsystem: "StateMachine")
                    settleInterruptedStart()
                    if case .restart = outcome {
                        self.startLiveStreaming()
                    }
                    return
                case .none:
                    break
                }
                let msg = "Failed to start live streaming: \(error.localizedDescription)"
                AppLogger.shared.error(msg, subsystem: "StateMachine", error: error)
                self.stateLock.lock()
                self.currentState = .error(msg)
                self.stateLock.unlock()
            }
        }
    }

 ///The active audio input mode driving the engine or configured for dictation.
    public var activeAudioInputMode: AudioInputMode {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch currentState {
        case .streaming, .starting, .finalizing:
            return liveCoordinator.activeAudioInputMode
        default:
            return appConfig.audioInputMode
        }
    }

 ///Dynamically switches the active audio input source (Microphone <-> System Audio).
 ///Non-blocking: `completion` fires once the switch has
 ///actually taken effect (or failed), on any thread/queue. This used to be `throws` and
 ///block its caller for up to 5s when switching to System Audio mid-session, for the same
 ///underlying reason startLiveStreaming did - see AudioInputSource.startStreaming's
 ///doc comment. The (releasing stateLock before the blocking call)
 ///is superseded by this: there is no longer a blocking call to release the lock around.
 ///
 ///`isCurrentlyStreaming` briefly included
 ///`.starting` in the lifecycle commit, letting a switch land while the
 ///*original* startLiveStreaming call was still mid-flight (the process tap's
 ///async setup can take up to 5s). That raced two independent async chains
 ///against the same `LiveStreamingCoordinator`: this switch's `newSource.startStreaming`
 ///would win, set `activeAudioSource` to the new source and start it successfully - and
 ///then the *original* start's own pending completion would still arrive afterward (as a
 ///`.failure`, since switching stops the old source mid-setup via
 ///`AudioCaptureProcessTap`'s start gate, which is exactly the cancellation mechanism from
 ///the non-blocking-start fix - see its doc comment). `startLiveStreaming`'s completion handler
 ///had no way to know a switch happened in the meantime, so it would unconditionally force
 ///`currentState =.error(...)` while the switched-to source was by then actually running
 ///and delivering audio, orphaned - an `AVAudioEngine` left recording indefinitely with the
 ///UI showing an error, recoverable only by quitting Echo. A first pass (6a4c66b) reverted
 ///to only `.streaming` counting as "currently streaming" and disabled the HUD's Mic/System
 ///pill during `.starting` to make the no-op visible - correct, but a UI patch over what's
 ///really a coordination gap: it stops the user from *triggering* the race, without making
 ///a switch requested during `.starting` actually do anything (and any other caller of
 ///switchAudioInputSource, not just the HUD pill, would still just silently no-op).
 ///
 ///This is the real fix: a switch requested during `.starting` now cancels the in-flight
 ///start (via pendingStartOutcome =.restart(mode), reusing the same cancellation gate
 ///the process tap already uses to stop the old source mid-setup) and queues a fresh
 ///startLiveStreaming call for the new mode, fired from startLiveStreaming's own
 ///completion handler once the cancelled start actually settles back to.idle - see its
 ///doc comment. Fast repeated toggling during `.starting` just fast-forwards to whichever
 ///mode the user last asked for, instead of doing nothing until the pill re-enables. An
 ///explicit stop/discard/shutdown while a restart is queued always wins over it (every
 ///stop-family site sets pendingStartOutcome =.stop unconditionally), and a switch call
 ///that arrives after a stop was already queued does not resurrect it as a restart - it
 ///just records the new preference for next time. The HUD pill's `.disabled`/opacity/help
 ///changes from 6a4c66b are reverted alongside this, since a tap during `.starting` now
 ///does something rather than being blocked.
    public func switchAudioInputSource(
        to mode: AudioInputMode,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void = { _ in }
    ) {
        stateLock.lock()

        if isLiveStartPending {
 //Record the preference immediately so it's correct even if nothing ends up
 //restarting (the.stop case just below).
            appConfig.audioInputMode = mode
            let shouldCancelInFlight = (pendingStartOutcome != .stop)
            if shouldCancelInFlight {
                pendingStartOutcome = .restart(mode)
                AppLogger.shared.info("Switch to \(mode.displayName) requested while a live streaming start is in flight; cancelling it and restarting with the new source.", subsystem: "StateMachine")
            }
 //else: a stop/discard/shutdown already claimed this pending start's interruption;
 //don't resurrect it as a restart, the user asked to stop.
            stateLock.unlock()
            if shouldCancelInFlight {
                liveCoordinator.discardStreaming()
            }
            completion(.success(()))
            return
        }

        let newSource: any AudioInputSource = (mode == .systemAudio) ? systemAudioCapture : primaryMicSource
        let includeMic = appConfig.includeMicrophoneInSystemAudio
        let selectedUID = appConfig.selectedMicDeviceID
        let isCurrentlyStreaming: Bool
        switch currentState {
        case .streaming:
            isCurrentlyStreaming = true
        default:
            isCurrentlyStreaming = false
        }
        stateLock.unlock()

        guard isCurrentlyStreaming else {
            stateLock.lock()
            appConfig.audioInputMode = mode
            stateLock.unlock()
            completion(.success(()))
            return
        }

        applySelectedMicrophoneDevice(selectedUID)
        var secSource: (any AudioInputSource)? = nil
        var secStatus: String? = nil
        if mode == .systemAudio && includeMic {
            if checkMicPermission() == .granted {
                secSource = secondaryMicSource
            } else {
                secStatus = "Microphone permission not granted - recording System Audio only."
            }
        }

        liveCoordinator.switchAudioInputSource(
            to: newSource,
            secondaryMicSource: secSource,
            secondaryMicStatus: secStatus
        ) { [weak self] result in
            guard let self = self else {
                completion(result)
                return
            }
            if case .success = result {
                self.stateLock.lock()
                self.appConfig.audioInputMode = mode
                self.stateLock.unlock()
            }
            completion(result)
        }
    }

    @discardableResult
    public func stopLiveStreaming(completion: (@Sendable (LiveSessionResult) -> Void)? = nil) -> LiveSessionResult {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopLiveStreamingLocked(completion: completion)
    }

    @discardableResult
    internal func stopLiveStreamingLocked(completion: (@Sendable (LiveSessionResult) -> Void)? = nil) -> LiveSessionResult {
        if isLiveStartPending {
            pendingStartOutcome = .stop
            currentState = .idle
            liveCoordinator.discardStreaming()
            AppLogger.shared.info("Cancelling in-flight live streaming start on stopLiveStreaming request.", subsystem: "StateMachine")
            let emptyResult = LiveSessionResult(
                sessionId: "",
                markdownFileURL: nil,
                audioArchiveURL: nil,
                duration: 0.0,
                wordCount: 0,
                fullTranscript: ""
            )
            completion?(emptyResult)
            return emptyResult
        }

        guard case .streaming(let sessionId, let startedAt) = currentState else {
            let emptyResult = LiveSessionResult(
                sessionId: "",
                markdownFileURL: nil,
                audioArchiveURL: nil,
                duration: 0.0,
                wordCount: 0,
                fullTranscript: ""
            )
            completion?(emptyResult)
            return emptyResult
        }

        playStopCueIfEnabled()
        currentState = .finalizing(sessionId: sessionId, startedAt: startedAt)

        return liveCoordinator.stopStreaming { [weak self] finalResult in
            guard let self = self else { return }
            self.stateLock.lock()
            self.currentState = .idle
            self.applyPendingModelSwapLocked()
            self.stateLock.unlock()
            completion?(finalResult)
        }
    }

    public func toggleLiveStreaming() {
        stateLock.lock()
        let state = currentState
        let startIsPending = isLiveStartPending
        if startIsPending {
            pendingStartOutcome = .stop
            currentState = .idle
        }
        stateLock.unlock()

        if startIsPending {
            liveCoordinator.discardStreaming()
            AppLogger.shared.info("Cancelling in-flight live streaming start on toggle request.", subsystem: "StateMachine")
            return
        }

        switch state {
        case .idle, .error:
            startLiveStreaming()
        case .streaming:
            _ = stopLiveStreaming()
        case .starting:
            AppLogger.shared.info("Cancelling in-flight live streaming start on toggle request.", subsystem: "StateMachine")
            _ = stopLiveStreaming()
        case .finalizing:
            AppLogger.shared.info("Live streaming toggle ignored: session is currently finalizing.", subsystem: "StateMachine")
        case .recording(let currentMode, _):
            AppLogger.shared.info("Stopping active recording on toggleLiveStreaming request.", subsystem: "StateMachine")
            stopRecording(mode: currentMode)
        case .transcribing:
            AppLogger.shared.warn("Cannot toggle live streaming while transcribing audio.", subsystem: "StateMachine")
        }
    }

 //MARK: - Cancel / Discard
 ///Immediately stops capture and discards whatever audio has been recorded so far,
 ///without transcribing or delivering it.
    public func discardRecording() {
        stateLock.lock()
        defer { stateLock.unlock() }

        if isLiveStartPending {
            pendingStartOutcome = .stop
            currentState = .idle
            liveCoordinator.discardStreaming()
            AppLogger.shared.info("Cancelling in-flight live streaming start on discard request.", subsystem: "StateMachine")
            return
        }

        switch currentState {
        case .recording:
            safetyCutoffItem?.cancel()
            safetyCutoffItem = nil
            _ = audioCapture.stopRecording()
            AudioCapture.clearEmergencyBuffer()
            AppLogger.shared.info("Recording discarded by user (Cancel) - audio dropped, not transcribed.", subsystem: "StateMachine")
            playStopCueIfEnabled()
            currentState = .idle
            applyPendingModelSwapLocked()

        case .streaming:
            liveCoordinator.discardStreaming()
            AppLogger.shared.info("Live streaming session discarded by user (Cancel) - audio dropped, files deleted.", subsystem: "StateMachine")
            playStopCueIfEnabled()
            currentState = .idle
            applyPendingModelSwapLocked()

        case .finalizing:
            AppLogger.shared.info("Discard ignored: session is currently finalizing.", subsystem: "StateMachine")

        default:
            AppLogger.shared.debug("discardRecording() called while not recording or streaming; ignoring.", subsystem: "StateMachine")
        }
    }
    
 //MARK: - Sound Cues
 ///Deliberately live at the engine layer (not AppState/SwiftUI) so cues fire with the
 ///right timing relative to capture, and so they also work in headless/console mode.
    private func playStartCueIfEnabled() {
        guard appConfig.soundCuesEnabled else { return }
        NSSound(named: "Tink")?.play()
    }
    
    private func playStopCueIfEnabled() {
        guard appConfig.soundCuesEnabled else { return }
        NSSound(named: "Pop")?.play()
    }
    
    private func transitionToIdle() {
        stateLock.lock()
        defer { stateLock.unlock() }
        currentState = .idle
        applyPendingModelSwapLocked()
    }

 //MARK: - Error Recovery
 ///Clears an `.error` state back to `.idle` WITHOUT attempting to start a new recording -
 ///distinct from `toggle(mode:)`'s own `.error` handling (below), which resets AND
 ///immediately retries with `startRecording(mode:)`. That auto-retry is what the HUD's
 ///"Dismiss" button used to trigger (via `AppState.toggleRecording(mode:.cursorPaste)`),
 ///which silently started a live-streaming session instead whenever Meeting Mode was
 ///the user's default (`AppState.toggleRecording`'s branch on `liveStreamingEnabledByDefault`
 ///ignores the explicit `mode:` argument). author call: Dismiss should just clear the error
 ///and let the error banner's own suggestion (see `MenuBarView.errorBody`) guide the fix,
 ///not silently attempt either kind of recording on the user's behalf.
 ///A no-op if currentState isn't `.error` (stale button tap after some other transition).
    public func clearError() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard case .error = currentState else { return }
        currentState = .idle
        applyPendingModelSwapLocked()
    }
    
 ///Applies a model swap deferred by updateConfig while currentState was
 ///.recording/.transcribing. Callers must already hold stateLock and must only
 ///call this once currentState is settled back to.idle (never while whisperEngine
 ///might still be in use on processingQueue).
 ///
 ///this used to also compute `oldFilename` here via
 ///`whisperEngine?.modelPath` before calling swapEngine. That read isn't safe
 ///from every caller: transitionToIdle reaches this while already running on
 ///processingQueue (fine), but discardRecording reaches this from the main
 ///thread - and swapEngine now mutates whisperEngine asynchronously on
 ///processingQueue (serializing model swaps, see its doc comment), so an earlier
 ///swap could still be in flight on processingQueue at the exact moment this ran
 ///on the main thread: an unsynchronized read racing an unsynchronized write to
 ///the same property. swapEngine now computes oldFilename itself, from inside
 ///its own processingQueue closure, where that read is actually serialized.
    private func applyPendingModelSwapLocked() {
        guard let pendingPath = pendingModelPath else { return }
        pendingModelPath = nil
        let newFilename = URL(fileURLWithPath: pendingPath).lastPathComponent
        AppLogger.shared.info("Applying deferred model change to '\(newFilename)' now that the engine is idle.", subsystem: "StateMachine")
        swapEngine(toPath: pendingPath, newFilename: newFilename)
    }
    
 ///Shuts down audio capture and deallocates whisper.cpp Metal context cleanly.
    public func shutdown() {
        stateLock.lock()
        if isLiveStartPending {
            pendingStartOutcome = .stop
        }
        safetyCutoffItem?.cancel()
        safetyCutoffItem = nil
        if case .streaming = currentState {
            _ = liveCoordinator.stopStreaming()
        } else if case .finalizing = currentState {
            _ = liveCoordinator.stopStreaming()
        } else if case .starting = currentState {
            liveCoordinator.discardStreaming()
        } else if liveCoordinator.isStreaming {
            _ = liveCoordinator.stopStreaming()
        }
        _ = audioCapture.stopRecording()
        _ = secondaryAudioCapture.stopRecording()
        AudioCapture.clearEmergencyBuffer()
        currentState = .idle
        _isEngineLoaded = false
        isEngineLoadInFlight = false
        stateLock.unlock()
        
 //freeing the whisper_context/Metal resources here
 //races with an in-flight stopAndTranscribe call - that runs engine.transcribe
 //on processingQueue deliberately WITHOUT holding stateLock (so long-running GPU
 //work never blocks the lock; see stopAndTranscribe's own structure). Ctrl-C or
 //Quit arriving mid-transcription would otherwise free the context out from under
 //that in-flight call - undefined behavior, potentially the exact kind of
 //Metal-resource crash this shutdown method was added to prevent, just from a
 //different trigger (mid-transcription instead of post-idle). Enqueuing the
 //actual free onto processingQueue - a serial queue - guarantees it only runs
 //after any transcription already in flight has finished, since it simply queues
 //behind it. stateLock is released before this call (not held across it) so a
 //still-running stopAndTranscribe's own transitionToIdle (which needs
 //stateLock) can't deadlock against it.
        processingQueue.sync {
            whisperEngine?.freeContext()
            whisperEngine = nil
        }
    }
}

