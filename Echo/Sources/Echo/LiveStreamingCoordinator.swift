import Foundation
import AppKit
import Combine
import Accelerate

///Inner lifecycle state of the streaming chunk processor.
public enum ChunkState: String, Equatable, Sendable {
    case idle = "idle"
    case buffering = "buffering"
    case transcribing = "transcribing"
}

///The result returned when a continuous live transcription session completes.
///Thread-safe single-value holder used to bridge a completion-based call back into a
///synchronous return for the AudioCapture test/mic convenience overload of startStreaming
///below. NSLock-guarded rather than a bare captured var, since the completion closure is
///`@Sendable`.
private final class SyncResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: Result<T, Error>?
    private var didSet = false

    func set(_ result: Result<T, Error>) {
        lock.lock()
        guard !didSet else {
            lock.unlock()
            return
        }
        value = result
        didSet = true
        lock.unlock()
        semaphore.signal()
    }

    func wait(timeout: DispatchTime = .now() + 5.0) -> Result<T, Error>? {
        _ = semaphore.wait(timeout: timeout)
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

internal enum AudioTrackKind: Sendable, Equatable {
    case primary
    case secondaryMic
}

internal struct TrackState {
    let ringBuffer: AudioRingBuffer
    var rollingWords: [String] = []
    var lastCommittedPhrase: String = ""
    var lastCommittedTranslatedPhrase: String = ""
    var firstSampleOriginNs: UInt64? = nil
    var generation: Int = 0
}

private struct PendingTrailingFlush: Sendable {
    let chunk: AudioRingBuffer.Chunk
    let trackKind: AudioTrackKind
    let trackAnchorCs: Int64
    let prompt: String?

    var chunkStartCs: Int64 {
        trackAnchorCs + Int64(round(Double(chunk.startSample) / 160.0))
    }
}

public struct LiveSessionResult: Sendable {
    public let sessionId: String
    public let markdownFileURL: URL?
    public let translationMarkdownFileURL: URL?
    public let audioArchiveURL: URL?
    public let sidecarURL: URL?
    public let duration: TimeInterval
    public let wordCount: Int
    public let fullTranscript: String

    public init(
        sessionId: String,
        markdownFileURL: URL?,
        translationMarkdownFileURL: URL? = nil,
        audioArchiveURL: URL?,
        sidecarURL: URL? = nil,
        duration: TimeInterval,
        wordCount: Int,
        fullTranscript: String
    ) {
        self.sessionId = sessionId
        self.markdownFileURL = markdownFileURL
        self.translationMarkdownFileURL = translationMarkdownFileURL
        self.audioArchiveURL = audioArchiveURL
        self.sidecarURL = sidecarURL
        self.duration = duration
        self.wordCount = wordCount
        self.fullTranscript = fullTranscript
    }
}

///Central coordinator for continuous live streaming transcription.
///
///Responsibilities:
///- Ingests 16kHz mono Float32 audio via `AudioRingBuffer`.
///- Slices chunks dynamically on >= 300ms pause triggers (1.2s floor, 3.5s ceiling).
///- Enforces a flat memory footprint (< 2MB) by purging committed audio.
///- Maintains a rolling 20-word `initial_prompt` context FIFO to preserve cross-chunk continuity.
///- Persists transcripts atomically (`fcntl(fd, F_FULLFSYNC)`) and optionally archives audio to date-partitioned storage.
///- Enforces duration guardrails (4-hour soft prompt, 5-hour hard stop).
///- Observes the Core Transparency & User Trust Principle (zero silent timeouts or actions).
public final class LiveStreamingCoordinator: ObservableObject, @unchecked Sendable {
    public static let shared = LiveStreamingCoordinator()

 //MARK: - Published Reactive Telemetry
    @Published public private(set) var isStreaming: Bool = false
    @Published public private(set) var currentTranscript: String = ""
    @Published public private(set) var interimPhrase: String = ""
    @Published public private(set) var currentTranslatedTranscript: String = ""
    @Published public private(set) var translatedInterimPhrase: String = ""
    @Published public private(set) var detectedLanguage: String? = nil
    @Published public private(set) var isTranslationEnabled: Bool = false
    @Published public private(set) var elapsedTime: TimeInterval = 0.0
    @Published public private(set) var chunkState: ChunkState = .idle
    @Published public private(set) var sessionMarkdownURL: URL?
    @Published public private(set) var sessionTranslationMarkdownURL: URL?
    @Published public private(set) var sessionAudioArchiveURL: URL?
    @Published public private(set) var transparencyAlert: String?
    @Published public private(set) var isDiarizationActive: Bool = false
    @Published public private(set) var secondaryMicStatus: String? = nil
    @Published public private(set) var isSecondaryMicActive: Bool = false

    public var speakerDiarizer: (any SpeakerDiarizing)? = nil
    private var diarizationTask: Task<Void, Never>?
    private var latestSpeakerSegments: [SpeakerSegment] = []
    private var lastDiarizationDuration: TimeInterval = 0.0

 ///Full current live transcript including both committed history and in-flight provisional buffer text.
 ///
 ///(2026-09-13, reviewer; found via the code audit): this used
 ///`!result.contains(pending)` to avoid double-appending pending text that's already
 ///been committed. A whole-string substring search matches ANYWHERE in transcript
 ///history, not just at the point pending would be appended - so if the speaker
 ///legitimately says the same short phrase again later in the session (very common:
 ///"yeah", "I think", "hold on"), the check silently drops that new occurrence from
 ///the live view because an earlier, unrelated occurrence already appears in
 ///`result`. `hasSuffix` targets the actual case this guard exists for - pending
 ///already being the tail of `result` because it was just committed - without
 ///matching unrelated earlier repeats.
    public var fullLiveTranscript: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        var result = currentTranscript
        if let pending = pendingProvisionalPhrase, !pending.isEmpty {
            if result.isEmpty {
                result = pending
            } else if !result.hasSuffix(pending) {
                result += " " + pending
            }
        }
        return result
    }

 ///Full current live translated transcript including in-flight provisional buffer text.
 ///See `fullLiveTranscript`'s note above - same dedup fix applies here.
    public var fullLiveTranslatedTranscript: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        var result = currentTranslatedTranscript
        if let pending = pendingProvisionalTranslatedPhrase, !pending.isEmpty {
            if result.isEmpty {
                result = pending
            } else if !result.hasSuffix(pending) {
                result += " " + pending
            }
        }
        return result
    }

 //MARK: - Callbacks
    public var onPhraseCommitted: (@Sendable (String) -> Void)?
    public var onTransparencyAlert: (@Sendable (String?) -> Void)?
    public var onSessionAutoStopped: (@Sendable (LiveSessionResult) -> Void)?
    public var onStreamingError: (@Sendable (Error) -> Void)?
    public var onWaitingForAudio: (@Sendable () -> Void)?
    public var onAudioReceived: (@Sendable () -> Void)?
    public var onTemporaryAudioDeletionFailed: (@Sendable (String) -> Void)?
    public var onAudioSourceReverted: (@Sendable (AudioInputMode) -> Void)?
    public var onSecondaryMicStatusChanged: (@Sendable (String?) -> Void)?
    internal var uptimeNanosecondsProvider: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

 //MARK: - Internal Dependencies
    private let ringBufferConfig: AudioRingBuffer.Configuration
    private var primaryTrack: TrackState
    private var secondaryMicTrack: TrackState
    private var sessionOriginUptimeNs: UInt64? = nil
    private var dualTrackSessionActive: Bool = false
    private var sessionWriter: LiveSessionWriter?
    private var completedTranscript: String = ""
    private var completedTranslatedTranscript: String = ""
    private var pendingProvisionalTrack: AudioTrackKind = .primary
    private var provisionalGeneration: UInt64 = 0
    private var pendingProvisionalPhrase: String? = nil
    private var pendingProvisionalTranslatedPhrase: String? = nil
    private var pendingProvisionalSegments: [TranscriptSegment]? = nil
    private var pendingProvisionalTranslatedSegments: [TranscriptSegment]? = nil
    private var pendingProvisionalCanContributeToPrompt: Bool = false
    public internal(set) var committedSegments: [TranscriptSegment] = []
    public internal(set) var committedTranslatedSegments: [TranscriptSegment] = []
    internal var provisionalCommitTimer: Timer? = nil
    public var provisionalDwellDuration: TimeInterval = 0.8
    private let stateLock = NSLock()
    private var streamingActive: Bool = false
 ///Monotonically increasing id for the current streaming session, bumped on every
 ///startStreaming and on every discardStreaming (, 2026-09-12 - see
 ///design history re: 190efa9 regression). A chunk dispatched under one generation
 ///that completes transcription AFTER that generation has been discarded/replaced
 ///is dropped instead of committing stale text - `streamingActive` alone can't
 ///distinguish "legitimate trailing commit during stopStreaming" (which flips
 ///streamingActive to false *before* committing the flush, on purpose) from "stale
 ///straggler chunk from a session the user already discarded."
    private var sessionGeneration: Int = 0
    private let processingQueue = DispatchQueue(label: "com.projectecho.Echo.LiveStreamingQueue", qos: .userInitiated)
    private let sourceLifecycleQueue = DispatchQueue(label: "com.projectecho.Echo.LiveSourceLifecycleQueue", qos: .userInitiated)

    // Source switch & rollback ownership tracking (guarded by stateLock; lifecycle calls serialized on sourceLifecycleQueue.async)
    private var switchGeneration: UInt64 = 0
    private var awaitingFirstAudioAfterSwitch: Bool = false
    private var previousSourceForFallback: (any AudioInputSource)? = nil
    private var pendingSwitchSource: (any AudioInputSource)? = nil
    private var pendingSwitchGeneration: UInt64 = 0
    private var pendingRollbackSource: (any AudioInputSource)? = nil
    private var pendingRollbackGeneration: UInt64 = 0

 //MARK: - Meeting Mode Session-Scoped Audio Buffer (MD1b, 4h Cap)
    private var sessionAudioBuffer: [Int16] = []
    public var sessionAudioBufferCap: Int = 230_400_000 // 4h cap at 16kHz (460.8 MB in RAM)
    public private(set) var isSessionAudioCapExceeded: Bool = false
    public var onSessionAudioCapReached: (@Sendable () -> Void)?
    public var onSessionAudioWarning: (@Sendable () -> Void)?
    private var hasFired350Warning: Bool = false

 //Session Speaker Map & Diarization State
    private var sessionSpeakerMap: [String: String] = [:]
    private var sessionLabeledIntervals: [TranscriptFormatter.LabeledInterval] = []
    private var nextSpeakerIndex: Int = 0
    private var diarizedPrefixEnd: TimeInterval = 0.0
    internal var lastAttributedSpeakerCount: Int = 0
    internal var consecutiveLowerCountPasses: Int = 0
    private var lastAttributedPrefixEnd: TimeInterval = 0.0
    private var latestFoldedClusters: Set<String> = []

 ///Thread-safe copy of accumulated session audio samples converted to Float32.
 ///Uses Accelerate vector operations directly over the unsafe buffer pointer to prevent
 ///bumping the reference count on `sessionAudioBuffer`, eliminating copy-on-write reallocation
 ///stalls on incoming audio capture callbacks.
    public var currentSessionAudioSamples: [Float] {
        return snapshotSessionAudioSamples().samples
    }

 ///Thread-safe snapshot returning the audio prefix duration (in seconds) and converted Float32 samples.
    internal func snapshotSessionAudioSamples() -> (prefixEnd: TimeInterval, samples: [Float]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let count = sessionAudioBuffer.count
        guard count > 0 else { return (0.0, []) }
        let prefixEnd = Double(count) / 16000.0
        var floats = [Float](repeating: 0, count: count)
        sessionAudioBuffer.withUnsafeBufferPointer { int16Buf in
            guard let int16Ptr = int16Buf.baseAddress else { return }
            floats.withUnsafeMutableBufferPointer { floatBuf in
                guard let floatPtr = floatBuf.baseAddress else { return }
                vDSP_vflt16(int16Ptr, 1, floatPtr, 1, vDSP_Length(count))
                var scale: Float = 1.0 / 32767.0
                vDSP_vsmul(floatPtr, 1, &scale, floatPtr, 1, vDSP_Length(count))
            }
        }
        return (prefixEnd, floats)
    }

 ///Thread-safe sample count of accumulated session audio buffer.
    public var currentSessionAudioSamplesCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionAudioBuffer.count
    }

 //Duration & Health Timers
    private var sessionTimer: Timer?
    private var sessionStartDate: Date?
    private var hasPromptedSoftLimit: Bool = false

 //Weak engine references passed at start
    private weak var activeWhisperEngine: (any WhisperTranscribing)?
    private weak var activeAudioSource: (any AudioInputSource)?
    private weak var activeSecondaryMicSource: (any AudioInputSource)?
    private var pendingSecondaryMicSource: (any AudioInputSource)? = nil
    private var activeConfig: AppConfig = AppConfig.default

    public init(ringBufferConfig: AudioRingBuffer.Configuration = .standard) {
        self.ringBufferConfig = ringBufferConfig
        self.primaryTrack = TrackState(ringBuffer: AudioRingBuffer(config: ringBufferConfig))
        self.secondaryMicTrack = TrackState(ringBuffer: AudioRingBuffer(config: ringBufferConfig))
    }

    private func updateSecondaryMicPublishedState(active: Bool, status: String?) {
        let block: @Sendable () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isSecondaryMicActive = active
            self.secondaryMicStatus = status
            self.onSecondaryMicStatusChanged?(status)
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func currentTrackAnchorCsLocked(for trackKind: AudioTrackKind) -> Int64 {
        guard let originNs = sessionOriginUptimeNs else { return 0 }
        let trackFirstNs = (trackKind == .primary ? primaryTrack.firstSampleOriginNs : secondaryMicTrack.firstSampleOriginNs) ?? originNs
        let deltaNs = trackFirstNs >= originNs ? (trackFirstNs - originNs) : 0
        return Int64(round(Double(deltaNs) / 10_000_000.0))
    }

    private func currentPrimaryAnchorSecondsLocked() -> Double {
        Double(currentTrackAnchorCsLocked(for: .primary)) / 100.0
    }

    private func resetTrackStateLocked(_ track: inout TrackState, armCueGuard: Bool) {
        track.ringBuffer.reset(resetCounter: true)
        if armCueGuard {
            track.ringBuffer.armStartCueGuard()
        }
        track.rollingWords.removeAll()
        track.lastCommittedPhrase = ""
        track.lastCommittedTranslatedPhrase = ""
        track.firstSampleOriginNs = nil
        track.generation += 1
    }

 //MARK: - Session Lifecycle

 ///Starts a continuous live streaming session.
 ///
 ///- Invariant: Callers must serialize calls between `startStreaming` and `stopStreaming`.
 ///In Echo, `DictationStateMachine` serializes all live transitions under its own lock,
 ///preventing concurrent start/stop races while `stopStreaming` drains `processingQueue`.
 ///
 ///- Parameters:
 ///- config: Current application configuration.
 ///- engine: Pre-warmed WhisperEngine instance.
 ///- audioSource: AudioInputSource controller (Microphone or System Audio).
 ///Starts a live streaming session. Non-blocking: this method returns immediately after
 ///synchronous local setup (LiveSessionWriter creation, ring buffer reset), and reports
 ///success or failure via `completion` once the underlying AudioInputSource has actually
 ///started delivering samples - which, for system audio, happens asynchronously via
 ///the Core Audio process tap and can take a noticeable moment. `completion` may fire on any
 ///thread/queue.
 ///
 ///this used to call `try audioSource.startStreaming`
 ///synchronously and return the session info as a normal `throws` return value. Since
 ///the old synchronous SystemAudioCapture.startStreaming used to block for up to 5s bridging
 ///its async setup, that made *this* method block for up to 5s too - and
 ///its caller, DictationStateMachine.startLiveStreaming, called it while holding
 ///stateLock. Now that AudioInputSource.startStreaming is itself completion-based (see
 ///its doc comment), this method stays non-blocking end-to-end.
    public func startStreaming(
        config: AppConfig,
        engine: any WhisperTranscribing,
        audioSource: any AudioInputSource,
        secondaryMicSource: (any AudioInputSource)? = nil,
        initialMicStatus: String? = nil,
        isDiarizationActive: Bool? = nil,
        diarizer: (any SpeakerDiarizing)? = nil,
        completion: @escaping @Sendable (Result<(sessionId: String, startDate: Date), Error>) -> Void = { _ in }
    ) {
        stateLock.lock()

        guard !streamingActive else {
            AppLogger.shared.warn("startStreaming() called while already streaming; ignoring.", subsystem: "LiveStreaming")
            let existing = (sessionWriter?.sessionId ?? "", sessionStartDate ?? Date())
            stateLock.unlock()
            completion(.success(existing))
            return
        }
        self.streamingActive = true
        self.sessionGeneration += 1
        let startGen = self.sessionGeneration

        let effectiveDiarization = isDiarizationActive ?? self.isDiarizationActive
        self.activeWhisperEngine = engine
        self.activeAudioSource = audioSource
        self.activeSecondaryMicSource = nil
        self.pendingSecondaryMicSource = secondaryMicSource
        self.activeConfig = config
        self.isDiarizationActive = effectiveDiarization
        if let d = diarizer {
            self.speakerDiarizer = d
        } else if self.speakerDiarizer == nil {
            self.speakerDiarizer = SpeakerDiarizer()
        }
        self.latestSpeakerSegments = []
        self.lastDiarizationDuration = 0.0
        self.sessionOriginUptimeNs = nil
        self.dualTrackSessionActive = false
        self.pendingProvisionalTrack = .primary
        self.provisionalGeneration &+= 1
        self.pendingProvisionalCanContributeToPrompt = false
        self.completedTranscript = ""
        self.completedTranslatedTranscript = ""
        self.pendingProvisionalPhrase = nil
        self.pendingProvisionalTranslatedPhrase = nil
        self.hasPromptedSoftLimit = false

        let startDate = Date()
        self.sessionStartDate = startDate

 //1. Initialize LiveSessionWriter
 //In Meeting Mode (live streaming sessions), audio archiving follows user preference (Decision A, B3 fix)
        let dumpURL = URL(fileURLWithPath: config.resolvedInboxDumpPath)
        let modelName = URL(fileURLWithPath: engine.modelPath).deletingPathExtension().lastPathComponent
        let writerConfig = LiveSessionWriter.Configuration(
            dumpDirectory: dumpURL,
            modelName: modelName,
            archiveAudio: config.archiveAudioRecordings,
            archiveFormat: config.audioArchiveFormat,
            enableTranslationFile: config.translationEnabled
        )

        let writer: LiveSessionWriter
        do {
            writer = try LiveSessionWriter(config: writerConfig, startDate: startDate)
        } catch {
            self.streamingActive = false
            self.activeWhisperEngine = nil
            self.activeAudioSource = nil
            self.pendingSecondaryMicSource = nil
            stateLock.unlock()
            completion(.failure(error))
            return
        }
        self.sessionWriter = writer
        let mdURL = writer.markdownFileURL
        let trURL = writer.translationMarkdownFileURL
        let audioURL = writer.audioArchiveURL

 //2. Reset Track States, Session Audio Buffer, and Diarization State
        sessionAudioBuffer.removeAll(keepingCapacity: false)
        isSessionAudioCapExceeded = false
        hasFired350Warning = false
        sessionSpeakerMap.removeAll()
        sessionLabeledIntervals.removeAll()
        nextSpeakerIndex = 0
        lastAttributedSpeakerCount = 0
        consecutiveLowerCountPasses = 0
        lastAttributedPrefixEnd = 0.0
        latestFoldedClusters.removeAll()
        diarizedPrefixEnd = 0.0
        resetTrackStateLocked(&primaryTrack, armCueGuard: config.soundCuesEnabled)
        resetTrackStateLocked(&secondaryMicTrack, armCueGuard: config.soundCuesEnabled)
        let initialSecondaryTrackGen = secondaryMicTrack.generation
        pendingProvisionalPhrase = nil
        pendingProvisionalTranslatedPhrase = nil
        pendingProvisionalSegments = nil
        pendingProvisionalTranslatedSegments = nil
        committedSegments = []
        committedTranslatedSegments = []
        pendingProvisionalCanContributeToPrompt = false
        completedTranscript = ""
        completedTranslatedTranscript = ""
        switchGeneration &+= 1
        let initialSwitchGen = switchGeneration
        awaitingFirstAudioAfterSwitch = false
        previousSourceForFallback = nil
        pendingSwitchSource = nil
        pendingSwitchGeneration = 0
        pendingRollbackSource = nil
        pendingRollbackGeneration = 0

        stateLock.unlock()

        updateSecondaryMicPublishedState(active: false, status: initialMicStatus)

 //3. Pre-wire primary callbacks immediately so synchronous callers/tests delivering frames right away are connected,
 //and re-wire on sourceLifecycleQueue right before hardware start so reused stored sources serialize behind prior teardowns.
        let wirePrimaryCallbacks: @Sendable () -> Void = { [weak self] in
            audioSource.onSamplesCaptured = { [weak self] samples in
                self?.handleIncomingSamples(samples, trackKind: .primary)
            }
            audioSource.onError = { [weak self] error in
                self?.handleAudioSourceError(error, from: audioSource, generation: initialSwitchGen)
            }
            audioSource.onWaitingForAudio = { [weak self] in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    self.onWaitingForAudio?()
                }
            }
        }
        let wireSecondaryCallbacks: @Sendable (any AudioInputSource) -> Void = { [weak self] secSource in
            secSource.onSamplesCaptured = { [weak self] samples in
                self?.handleIncomingSamples(samples, trackKind: .secondaryMic)
            }
            secSource.onError = { [weak self] error in
                self?.handleSecondaryMicError(error, from: secSource, sessionGen: startGen, trackGen: initialSecondaryTrackGen)
            }
            secSource.onWaitingForAudio = nil
        }

        wirePrimaryCallbacks()
        if let secSource = secondaryMicSource {
            wireSecondaryCallbacks(secSource)
        }

 //4. Start Hardware Streaming Capture serialized on sourceLifecycleQueue
        sourceLifecycleQueue.async { [weak self] in
            guard let self = self else { return }

            self.stateLock.lock()
            let stillStarting = self.streamingActive
                && self.sessionGeneration == startGen
                && self.switchGeneration == initialSwitchGen
            self.stateLock.unlock()

            guard stillStarting else {
                completion(.failure(SystemAudioCaptureError.cancelled))
                return
            }

            let startPrimary: @Sendable (Bool, String?) -> Void = { [weak self] secondaryStarted, resolvedMicStatus in
                guard let self = self else { return }

                self.stateLock.lock()
                let primaryStillValid = self.streamingActive
                    && self.sessionGeneration == startGen
                    && self.switchGeneration == initialSwitchGen
                self.stateLock.unlock()

                guard primaryStillValid else {
                    completion(.failure(SystemAudioCaptureError.cancelled))
                    return
                }

                wirePrimaryCallbacks()
                audioSource.startStreaming { [weak self] result in
                    guard let self = self else { return }
                    self.sourceLifecycleQueue.async { [weak self] in
                        guard let self = self else { return }
                        switch result {
                        case .failure(let error):
                            self.stateLock.lock()
                            let shouldRollbackHere = self.streamingActive && self.sessionGeneration == startGen
                            if shouldRollbackHere {
                                self.streamingActive = false
                                self.sessionWriter = nil
                                self.activeAudioSource = nil
                                self.activeSecondaryMicSource = nil
                                self.pendingSecondaryMicSource = nil
                                self.dualTrackSessionActive = false
                                self.activeWhisperEngine = nil
                                self.sessionStartDate = nil
                                self.diarizationTask?.cancel()
                                self.diarizationTask = nil
                            }
                            let ownsPrimary = self.isSourceOwnedLocked(audioSource)
                            let ownsSecondary = secondaryMicSource.map { self.isSourceOwnedLocked($0) } ?? false
                            self.stateLock.unlock()

                            if !ownsPrimary {
                                audioSource.onSamplesCaptured = nil
                                audioSource.onError = nil
                                audioSource.onWaitingForAudio = nil
                            }
                            if shouldRollbackHere, secondaryStarted, let secSource = secondaryMicSource, !ownsSecondary {
                                secSource.onSamplesCaptured = nil
                                secSource.onError = nil
                                secSource.onWaitingForAudio = nil
                                secSource.stopStreaming()
                            }
                            if shouldRollbackHere {
                                self.updateSecondaryMicPublishedState(active: false, status: nil)
                            }
                            AppLogger.shared.error("Failed to start audio source for live streaming: \(error.localizedDescription)", subsystem: "LiveStreaming")
                            completion(.failure(error))

                        case .success:
                            self.stateLock.lock()
                            let sessionStillCurrent = self.streamingActive
                                && self.sessionGeneration == startGen
                                && self.switchGeneration == initialSwitchGen
                            let ownsPrimary = self.isSourceOwnedLocked(audioSource)
                            self.stateLock.unlock()

                            guard sessionStillCurrent else {
                                if !ownsPrimary {
                                    audioSource.onSamplesCaptured = nil
                                    audioSource.onError = nil
                                    audioSource.onWaitingForAudio = nil
                                    audioSource.stopStreaming()
                                }
                                completion(.failure(SystemAudioCaptureError.cancelled))
                                return
                            }

                            if effectiveDiarization {
                                self.startDiarizationLoop()
                            }

                            self.updateSecondaryMicPublishedState(active: secondaryStarted, status: resolvedMicStatus)

 //5. Update State on Main Thread
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self else { return }
                                self.provisionalCommitTimer?.invalidate()
                                self.provisionalCommitTimer = nil
                                self.isStreaming = true
                                self.currentTranscript = ""
                                self.interimPhrase = ""
                                self.currentTranslatedTranscript = ""
                                self.translatedInterimPhrase = ""
                                self.detectedLanguage = nil
                                self.isTranslationEnabled = config.translationEnabled
                                self.elapsedTime = 0.0
                                self.chunkState = .buffering
                                self.sessionMarkdownURL = mdURL
                                self.sessionTranslationMarkdownURL = trURL
                                self.sessionAudioArchiveURL = audioURL
                                self.transparencyAlert = nil
                                self.onTransparencyAlert?(nil)
                                self.startDurationTimer()
                            }

                            AppLogger.shared.info("Live streaming session started [Session ID: \(writer.sessionId), Audio Archive: \(writer.audioArchiveURL != nil ? "wav" : "disabled"), Translation: \(config.translationEnabled), Diarization: \(self.isDiarizationActive), SecondaryMic: \(secondaryStarted)]", subsystem: "LiveStreaming")
                            completion(.success((writer.sessionId, writer.sessionStartDate)))
                        }
                    }
                }
            }

            if let secSource = secondaryMicSource {
                if let secCapture = secSource as? AudioCapture {
                    secCapture.setInputDevice(uid: config.selectedMicDeviceID)
                }
                wireSecondaryCallbacks(secSource)
                secSource.startStreaming { [weak self] secResult in
                    guard let self = self else { return }
                    self.sourceLifecycleQueue.async { [weak self] in
                        guard let self = self else { return }
                        switch secResult {
                        case .success:
                            self.stateLock.lock()
                            let stillValid = self.streamingActive
                                && self.sessionGeneration == startGen
                                && self.switchGeneration == initialSwitchGen
                            if stillValid {
                                self.pendingSecondaryMicSource = nil
                                self.activeSecondaryMicSource = secSource
                                self.dualTrackSessionActive = true
                            }
                            let ownsSec = self.isSourceOwnedLocked(secSource)
                            self.stateLock.unlock()

                            guard stillValid else {
                                if !ownsSec {
                                    secSource.onSamplesCaptured = nil
                                    secSource.onError = nil
                                    secSource.onWaitingForAudio = nil
                                    secSource.stopStreaming()
                                }
                                completion(.failure(SystemAudioCaptureError.cancelled))
                                return
                            }
                            startPrimary(true, nil)

                        case .failure(let micError):
                            self.stateLock.lock()
                            if self.pendingSecondaryMicSource === secSource {
                                self.pendingSecondaryMicSource = nil
                            }
                            let ownsSec = self.isSourceOwnedLocked(secSource)
                            self.stateLock.unlock()

                            if !ownsSec {
                                secSource.onSamplesCaptured = nil
                                secSource.onError = nil
                                secSource.onWaitingForAudio = nil
                            }
                            AppLogger.shared.warn("Secondary microphone failed to start (\(micError.localizedDescription)); continuing with System Audio only.", subsystem: "LiveStreaming")
                            startPrimary(false, "Microphone unavailable - recording System Audio only.")
                        }
                    }
                }
            } else {
                startPrimary(false, initialMicStatus)
            }
        }
    }

 ///Convenience overload supporting existing callers and unit tests passing AudioCapture
 ///directly. Stays synchronous/`throws`: AudioCapture's startStreaming(completion:) fires
 ///immediately on sourceLifecycleQueue, so awaiting SyncResultBox resolves quickly without
 ///touching the async Core Audio process-tap path.
    @discardableResult
    public func startStreaming(
        config: AppConfig,
        engine: any WhisperTranscribing,
        audioCapture: AudioCapture,
        isDiarizationActive: Bool? = nil,
        diarizer: (any SpeakerDiarizing)? = nil
    ) throws -> (sessionId: String, startDate: Date) {
        let box = SyncResultBox<(sessionId: String, startDate: Date)>()
        startStreaming(config: config, engine: engine, audioSource: audioCapture, isDiarizationActive: isDiarizationActive, diarizer: diarizer) { result in
            box.set(result)
        }
        switch box.wait() {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case nil:
            throw SystemAudioCaptureError.streamInitFailed("AudioCapture.startStreaming() did not complete synchronously as expected.")
        }
    }

 ///The current audio archive destination URL if recording is active, thread-safe.
    public var currentAudioArchiveURL: URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionWriter?.audioArchiveURL
    }

 ///The input mode currently driving the live stream, or microphone if inactive.
    public var activeAudioInputMode: AudioInputMode {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeAudioSource?.mode ?? .microphone
    }

    private func isSourceOwnedLocked(_ source: any AudioInputSource) -> Bool {
        if let active = activeAudioSource, active === source { return true }
        if let activeSec = activeSecondaryMicSource, activeSec === source { return true }
        if let pendingSec = pendingSecondaryMicSource, pendingSec === source { return true }
        if let pendingSwitch = pendingSwitchSource, pendingSwitch === source { return true }
        if let pendingRollback = pendingRollbackSource, pendingRollback === source { return true }
        return false
    }

    private func detachAndStopSourcesAsync(_ sources: [any AudioInputSource]) {
        guard !sources.isEmpty else { return }
        var seen = Set<ObjectIdentifier>()
        let uniqueSources = sources.filter { seen.insert(ObjectIdentifier($0)).inserted }
        sourceLifecycleQueue.async {
            for source in uniqueSources {
                source.onSamplesCaptured = nil
                source.onError = nil
                source.onWaitingForAudio = nil
                source.stopStreaming()
            }
        }
    }

 ///Dynamically switches the active audio input source (e.g. Microphone <-> System Audio)
 ///during live streaming. Non-blocking: serializes all source lifecycle work on
 ///`sourceLifecycleQueue.async` without holding `stateLock`.
    public func switchAudioInputSource(
        to newSource: any AudioInputSource,
        secondaryMicSource: (any AudioInputSource)? = nil,
        secondaryMicStatus: String? = nil,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void = { _ in }
    ) {
        stateLock.lock()
        guard streamingActive else {
            stateLock.unlock()
            completion(.success(()))
            return
        }
        switchGeneration &+= 1
        let gen = switchGeneration
        let currentSessionGen = sessionGeneration
        let oldSource = activeAudioSource
        let oldSecondary = activeSecondaryMicSource
        pendingSwitchSource = newSource
        pendingSwitchGeneration = gen
        pendingSecondaryMicSource = secondaryMicSource
        awaitingFirstAudioAfterSwitch = false
        previousSourceForFallback = nil
        let supersededRollback = pendingRollbackSource
        pendingRollbackSource = nil
        pendingRollbackGeneration = 0
        stateLock.unlock()

        sourceLifecycleQueue.async { [weak self] in
            guard let self = self else { return }

            if let rb = supersededRollback, rb !== newSource {
                rb.onSamplesCaptured = nil
                rb.onError = nil
                rb.onWaitingForAudio = nil
                rb.stopStreaming()
            }

            // Re-verify generation before wiring/starting in case stopStreaming or another switch already superseded us
            self.stateLock.lock()
            guard self.streamingActive, self.switchGeneration == gen else {
                if self.pendingSwitchGeneration == gen {
                    self.pendingSwitchSource = nil
                    self.pendingSwitchGeneration = 0
                    self.pendingSecondaryMicSource = nil
                }
                self.stateLock.unlock()
                completion(.success(()))
                return
            }
            self.stateLock.unlock()

            newSource.onSamplesCaptured = { [weak self] samples in
                self?.handleIncomingSamples(samples, trackKind: .primary)
            }
            newSource.onError = { [weak self] error in
                self?.handleAudioSourceError(error, from: newSource, generation: gen)
            }
            newSource.onWaitingForAudio = { [weak self] in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    self.onWaitingForAudio?()
                }
            }

            newSource.startStreaming { [weak self] result in
                guard let self = self else { return }
                self.sourceLifecycleQueue.async { [weak self] in
                    guard let self = self else { return }
                    switch result {
                    case .failure(let error):
                        self.stateLock.lock()
                        if self.pendingSwitchGeneration == gen {
                            self.pendingSwitchSource = nil
                            self.pendingSwitchGeneration = 0
                            self.pendingSecondaryMicSource = nil
                        }
                        let stillOwned = self.isSourceOwnedLocked(newSource)
                        self.stateLock.unlock()

                        if !stillOwned {
                            newSource.onSamplesCaptured = nil
                            newSource.onError = nil
                            newSource.onWaitingForAudio = nil
                        }
                        AppLogger.shared.error("Failed to start new audio source \(type(of: newSource)): \(error.localizedDescription)", subsystem: "LiveStreaming")
                        completion(.failure(error))

                    case .success:
                        self.stateLock.lock()
                        if self.pendingSwitchGeneration == gen {
                            self.pendingSwitchSource = nil
                            self.pendingSwitchGeneration = 0
                        }
                        guard self.streamingActive, self.switchGeneration == gen else {
                            self.pendingSecondaryMicSource = nil
                            let stillOwned = self.isSourceOwnedLocked(newSource)
                            self.stateLock.unlock()
                            if !stillOwned {
                                newSource.onSamplesCaptured = nil
                                newSource.onError = nil
                                newSource.onWaitingForAudio = nil
                                newSource.stopStreaming()
                            }
                            completion(.success(()))
                            return
                        }
                        self.activeAudioSource = newSource
                        if let old = oldSource, old !== newSource {
                            self.previousSourceForFallback = old
                            self.awaitingFirstAudioAfterSwitch = true
                        }

                        var flushedSecondary: PendingTrailingFlush? = nil
                        let flushEngine = self.activeWhisperEngine
                        let flushLanguage = self.activeConfig.language
                        if secondaryMicSource == nil {
                            let secAnchor = self.currentTrackAnchorCsLocked(for: .secondaryMic)
                            let secPrompt = self.buildInitialPrompt(for: .secondaryMic)
                            if let secChunk = self.secondaryMicTrack.ringBuffer.flushChunk() {
                                flushedSecondary = PendingTrailingFlush(
                                    chunk: secChunk,
                                    trackKind: .secondaryMic,
                                    trackAnchorCs: secAnchor,
                                    prompt: secPrompt
                                )
                            }
                            self.activeSecondaryMicSource = nil
                            self.pendingSecondaryMicSource = nil
                            self.secondaryMicTrack.generation += 1
                        }
                        let selectedUID = self.activeConfig.selectedMicDeviceID
                        self.stateLock.unlock()

                        if let flush = flushedSecondary {
                            self.processingQueue.async { [weak self] in
                                self?.processTrailingChunkSync(
                                    flush: flush,
                                    engine: flushEngine,
                                    language: flushLanguage,
                                    stopGeneration: currentSessionGen,
                                    commitProvisionalFirst: false
                                )
                            }
                        }

                        if let old = oldSource, old !== newSource {
                            old.onSamplesCaptured = nil
                            old.onError = nil
                            old.onWaitingForAudio = nil
                            old.stopStreaming()
                        }

                        if let oldSec = oldSecondary, oldSec !== secondaryMicSource, oldSec !== newSource {
                            oldSec.onSamplesCaptured = nil
                            oldSec.onError = nil
                            oldSec.onWaitingForAudio = nil
                            oldSec.stopStreaming()
                        }

                        if let secSource = secondaryMicSource, newSource.mode == .systemAudio {
                            if let secCapture = secSource as? AudioCapture {
                                secCapture.setInputDevice(uid: selectedUID)
                            }
                            self.stateLock.lock()
                            self.resetTrackStateLocked(&self.secondaryMicTrack, armCueGuard: false)
                            let secTrackGen = self.secondaryMicTrack.generation
                            self.stateLock.unlock()

                            secSource.onSamplesCaptured = { [weak self] samples in
                                self?.handleIncomingSamples(samples, trackKind: .secondaryMic)
                            }
                            secSource.onError = { [weak self] err in
                                self?.handleSecondaryMicError(err, from: secSource, sessionGen: currentSessionGen, trackGen: secTrackGen)
                            }
                            secSource.onWaitingForAudio = nil
                            secSource.startStreaming { [weak self] secRes in
                                guard let self = self else { return }
                                self.sourceLifecycleQueue.async { [weak self] in
                                    guard let self = self else { return }
                                    self.stateLock.lock()
                                    let stillCurrent = self.streamingActive && self.switchGeneration == gen
                                    switch secRes {
                                    case .success:
                                        if stillCurrent {
                                            self.pendingSecondaryMicSource = nil
                                            self.activeSecondaryMicSource = secSource
                                            self.dualTrackSessionActive = true
                                            self.stateLock.unlock()
                                            self.updateSecondaryMicPublishedState(active: true, status: nil)
                                        } else {
                                            let ownsSec = self.isSourceOwnedLocked(secSource)
                                            self.stateLock.unlock()
                                            if !ownsSec {
                                                secSource.onSamplesCaptured = nil
                                                secSource.onError = nil
                                                secSource.onWaitingForAudio = nil
                                                secSource.stopStreaming()
                                            }
                                        }
                                    case .failure(let micErr):
                                        if self.pendingSecondaryMicSource === secSource {
                                            self.pendingSecondaryMicSource = nil
                                        }
                                        let ownsSec = self.isSourceOwnedLocked(secSource)
                                        self.stateLock.unlock()
                                        if !ownsSec {
                                            secSource.onSamplesCaptured = nil
                                            secSource.onError = nil
                                            secSource.onWaitingForAudio = nil
                                        }
                                        if stillCurrent {
                                            self.updateSecondaryMicPublishedState(active: false, status: "Microphone unavailable - recording System Audio only.")
                                        }
                                        AppLogger.shared.warn("Secondary mic failed to start on source switch (\(micErr.localizedDescription)); continuing with System Audio only.", subsystem: "LiveStreaming")
                                    }
                                    AppLogger.shared.info("Switched live streaming audio input source to \(type(of: newSource))", subsystem: "LiveStreaming")
                                    completion(.success(()))
                                }
                            }
                        } else {
                            self.updateSecondaryMicPublishedState(active: false, status: newSource.mode == .systemAudio ? secondaryMicStatus : nil)
                            AppLogger.shared.info("Switched live streaming audio input source to \(type(of: newSource))", subsystem: "LiveStreaming")
                            completion(.success(()))
                        }
                    }
                }
            }
        }
    }

    private func handleSecondaryMicError(
        _ error: Error,
        from failedMic: any AudioInputSource,
        sessionGen: Int,
        trackGen: Int
    ) {
        sourceLifecycleQueue.async { [weak self] in
            guard let self = self else { return }

            self.stateLock.lock()
            guard self.streamingActive,
                  self.sessionGeneration == sessionGen,
                  self.secondaryMicTrack.generation == trackGen,
                  (self.activeSecondaryMicSource === failedMic || self.pendingSecondaryMicSource === failedMic) else {
                self.stateLock.unlock()
                return
            }

            self.secondaryMicTrack.generation += 1
            if self.activeSecondaryMicSource === failedMic {
                self.activeSecondaryMicSource = nil
            }
            if self.pendingSecondaryMicSource === failedMic {
                self.pendingSecondaryMicSource = nil
            }

            let secAnchorCs = self.currentTrackAnchorCsLocked(for: .secondaryMic)
            let secPrompt = self.buildInitialPrompt(for: .secondaryMic)
            let engine = self.activeWhisperEngine
            let language = self.activeConfig.language
            let trailingMicChunk = self.secondaryMicTrack.ringBuffer.flushChunk()
            let stillOwned = self.isSourceOwnedLocked(failedMic)
            self.stateLock.unlock()

            if !stillOwned {
                failedMic.onSamplesCaptured = nil
                failedMic.onError = nil
                failedMic.onWaitingForAudio = nil
                failedMic.stopStreaming()
            }

            let statusMsg = "Microphone disconnected - continuing with System Audio only."
            AppLogger.shared.warn("Secondary microphone error mid-session (\(error.localizedDescription)); continuing with System Audio only.", subsystem: "LiveStreaming")
            self.updateSecondaryMicPublishedState(active: false, status: statusMsg)

            if let chunk = trailingMicChunk {
                let flush = PendingTrailingFlush(
                    chunk: chunk,
                    trackKind: .secondaryMic,
                    trackAnchorCs: secAnchorCs,
                    prompt: secPrompt
                )
                self.processingQueue.async { [weak self] in
                    self?.processTrailingChunkSync(
                        flush: flush,
                        engine: engine,
                        language: language,
                        stopGeneration: sessionGen,
                        commitProvisionalFirst: false
                    )
                }
            }
        }
    }

    private func handleAudioSourceError(
        _ error: Error,
        from failedSource: (any AudioInputSource)? = nil,
        generation: UInt64? = nil
    ) {
        sourceLifecycleQueue.async { [weak self] in
            guard let self = self else { return }

            self.stateLock.lock()
            guard self.streamingActive else {
                self.stateLock.unlock()
                return
            }
            if let gen = generation, gen != self.switchGeneration {
                self.stateLock.unlock()
                return
            }

            if self.awaitingFirstAudioAfterSwitch, let prevSource = self.previousSourceForFallback {
                let rollbackGen = self.switchGeneration
                self.awaitingFirstAudioAfterSwitch = false
                self.previousSourceForFallback = nil
                self.pendingRollbackSource = prevSource
                self.pendingRollbackGeneration = rollbackGen
                let currentFailed = failedSource ?? self.activeAudioSource
                let secToStop = self.activeSecondaryMicSource ?? self.pendingSecondaryMicSource
                self.activeSecondaryMicSource = nil
                self.pendingSecondaryMicSource = nil
                self.secondaryMicTrack.generation += 1
                self.stateLock.unlock()

                AppLogger.shared.warn("Switched audio source failed before delivering audio (\(error.localizedDescription)); rolling back to \(prevSource.mode.displayName).", subsystem: "LiveStreaming")

                if let failed = currentFailed, failed !== prevSource {
                    failed.onSamplesCaptured = nil
                    failed.onError = nil
                    failed.onWaitingForAudio = nil
                    failed.stopStreaming()
                }
                if let sec = secToStop, sec !== prevSource {
                    sec.onSamplesCaptured = nil
                    sec.onError = nil
                    sec.onWaitingForAudio = nil
                    sec.stopStreaming()
                }
                self.updateSecondaryMicPublishedState(active: false, status: nil)

                prevSource.onSamplesCaptured = { [weak self] samples in
                    self?.handleIncomingSamples(samples, trackKind: .primary)
                }
                prevSource.onError = { [weak self] err in
                    self?.handleAudioSourceError(err, from: prevSource, generation: rollbackGen)
                }
                prevSource.onWaitingForAudio = { [weak self] in
                    guard let self = self else { return }
                    DispatchQueue.main.async {
                        self.onWaitingForAudio?()
                    }
                }

                prevSource.startStreaming { [weak self] restartResult in
                    guard let self = self else { return }
                    self.sourceLifecycleQueue.async { [weak self] in
                        guard let self = self else { return }
                        self.stateLock.lock()
                        let isCurrent = self.streamingActive
                            && self.switchGeneration == rollbackGen
                            && self.pendingRollbackGeneration == rollbackGen
                            && self.pendingRollbackSource === prevSource

                        switch restartResult {
                        case .success:
                            if !isCurrent {
                                // Stale rollback .success: never clear a newer attempt's pendingRollbackSource,
                                // and only stop prevSource if no slot (active, pendingSwitch, pendingRollback) owns it.
                                let owned = self.isSourceOwnedLocked(prevSource)
                                self.stateLock.unlock()
                                if !owned {
                                    prevSource.onSamplesCaptured = nil
                                    prevSource.onError = nil
                                    prevSource.onWaitingForAudio = nil
                                    prevSource.stopStreaming()
                                }
                                return
                            }

                            self.pendingRollbackSource = nil
                            self.pendingRollbackGeneration = 0
                            self.activeAudioSource = prevSource
                            let revertedMode = prevSource.mode
                            let revertedCallback = self.onAudioSourceReverted
                            self.stateLock.unlock()

                            let alertMsg = "System Audio returned silence - reverted to Microphone. Check Audio Capture permission in System Settings."
                            DispatchQueue.main.async { [weak self] in
                                self?.transparencyAlert = alertMsg
                                self?.onTransparencyAlert?(alertMsg)
                            }
                            revertedCallback?(revertedMode)
                            AppLogger.shared.info("Auto-reverted live streaming source to \(revertedMode.displayName) after System Audio error.", subsystem: "LiveStreaming")

                        case .failure(let restartError):
                            if !isCurrent {
                                // Stale rollback .failure: leave any newer session/switch completely untouched.
                                self.stateLock.unlock()
                                return
                            }

                            self.pendingRollbackSource = nil
                            self.pendingRollbackGeneration = 0
                            self.stateLock.unlock()

                            AppLogger.shared.error("Rollback to \(prevSource.mode.displayName) failed: \(restartError.localizedDescription)", subsystem: "LiveStreaming", error: restartError)
                            _ = self.stopStreaming()
                            self.onStreamingError?(restartError)
                        }
                    }
                }
                return
            }

            self.stateLock.unlock()
            AppLogger.shared.error("Active audio source reported fatal error: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
            _ = self.stopStreaming()
            self.onStreamingError?(error)
        }
    }

 ///Test-only entry point that drives the same chunk-dispatch/commit pipeline
 ///production code uses (`dispatchChunkToWhisper`), without requiring a live
 ///`AudioCapture` microphone tap or the full `startStreaming` lifecycle. Exists
 ///specifically so Verification Plan item 5 (initial_prompt echo-back resilience)
 ///is testable against a `WhisperTranscribing` double instead of a live ggml model.
 ///Not called from production code.
    internal func dispatchChunkForTesting(
        _ samples: [Float],
        startSample: Int64 = 0,
        trackKind: AudioTrackKind = .primary,
        trackAnchorCs: Int64 = 0,
        engine: any WhisperTranscribing,
        config: AppConfig = .default
    ) {
        stateLock.lock()
        activeWhisperEngine = engine
        activeConfig = config
        streamingActive = true
        sessionGeneration += 1
        isStreaming = true
        if trackKind == .secondaryMic {
            dualTrackSessionActive = true
        }
        let trackGen = (trackKind == .primary ? primaryTrack.generation : secondaryMicTrack.generation)
        if trackKind == .primary {
            let int16s = samples.map { sample in
                Int16(max(-32768.0, min(32767.0, round(sample * 32767.0))))
            }
            if sessionAudioBuffer.count + int16s.count <= sessionAudioBufferCap {
                sessionAudioBuffer.append(contentsOf: int16s)
            }
        }
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.isTranslationEnabled = config.translationEnabled
        }
        dispatchChunkToWhisper(
            AudioRingBuffer.Chunk(samples: samples, startSample: startSample),
            trackKind: trackKind,
            trackAnchorCs: trackAnchorCs,
            trackGeneration: trackGen
        )
    }

    internal func setStreamingActiveForTesting(_ active: Bool) {
        stateLock.lock()
        streamingActive = active
        isStreaming = active
        stateLock.unlock()
    }

 ///Stops the live streaming session, flushes remaining audio, and finalizes disk files.
 ///If `completion` is provided, trailing inference, Stage 2 relabeling, and disk writes execute asynchronously on `processingQueue`.
 ///If `completion` is nil, execution finishes synchronously on `processingQueue` before returning (without awaiting async Stage 2).
    @discardableResult
    public func stopStreaming(completion: (@Sendable (LiveSessionResult) -> Void)? = nil) -> LiveSessionResult {
        stateLock.lock()

        guard streamingActive else {
            let res = LiveSessionResult(
                sessionId: "",
                markdownFileURL: nil,
                audioArchiveURL: nil,
                sidecarURL: nil,
                duration: 0.0,
                wordCount: 0,
                fullTranscript: completedTranscript.isEmpty ? currentTranscript : completedTranscript
            )
            stateLock.unlock()
            completion?(res)
            return res
        }
        streamingActive = false
        switchGeneration &+= 1
        awaitingFirstAudioAfterSwitch = false
        previousSourceForFallback = nil
        let liveTask = diarizationTask
        diarizationTask?.cancel()
        diarizationTask = nil

 //1. Capture all audio sources to tear down asynchronously off stateLock
        let sourcesToStop: [any AudioInputSource] = [
            activeAudioSource,
            activeSecondaryMicSource,
            pendingSecondaryMicSource,
            pendingSwitchSource,
            pendingRollbackSource
        ].compactMap { $0 }
        activeSecondaryMicSource = nil
        pendingSecondaryMicSource = nil
        pendingSwitchSource = nil
        pendingSwitchGeneration = 0
        pendingRollbackSource = nil
        pendingRollbackGeneration = 0

 //2. Stop timers
        stopDurationTimer()
        DispatchQueue.main.async { [weak self] in
            self?.provisionalCommitTimer?.invalidate()
            self?.provisionalCommitTimer = nil
        }

 //3. Flush any pending speech in both primary and secondary ring buffers in chronological chunkStartCs order
        let primaryAnchorCs = currentTrackAnchorCsLocked(for: .primary)
        let secondaryAnchorCs = currentTrackAnchorCsLocked(for: .secondaryMic)
        let primaryPrompt = buildInitialPrompt(for: .primary)
        let secondaryPrompt = buildInitialPrompt(for: .secondaryMic)
        var trailingFlushes: [PendingTrailingFlush] = []
        if let primaryChunk = primaryTrack.ringBuffer.flushChunk() {
            trailingFlushes.append(PendingTrailingFlush(
                chunk: primaryChunk,
                trackKind: .primary,
                trackAnchorCs: primaryAnchorCs,
                prompt: primaryPrompt
            ))
        }
        if let secondaryChunk = secondaryMicTrack.ringBuffer.flushChunk() {
            trailingFlushes.append(PendingTrailingFlush(
                chunk: secondaryChunk,
                trackKind: .secondaryMic,
                trackAnchorCs: secondaryAnchorCs,
                prompt: secondaryPrompt
            ))
        }
        trailingFlushes.sort { $0.chunkStartCs < $1.chunkStartCs }
        let sortedTrailingFlushes = trailingFlushes

        let engine = self.activeWhisperEngine
        let language = self.activeConfig.language
        let stopGeneration = self.sessionGeneration

 //Release stateLock BEFORE enqueuing async source teardown and draining processingQueue
        stateLock.unlock()
        detachAndStopSourcesAsync(sourcesToStop)

        if let completion = completion {
            processingQueue.async { [weak self] in
                guard let self = self else { return }
                Task {
                    let result = await self.finalizeStop(
                        trailingFlushes: sortedTrailingFlushes,
                        engine: engine,
                        language: language,
                        stopGeneration: stopGeneration,
                        liveDiarizationTask: liveTask
                    )
                    completion(result)
                }
            }
            return LiveSessionResult(
                sessionId: "",
                markdownFileURL: nil,
                audioArchiveURL: nil,
                sidecarURL: nil,
                duration: 0.0,
                wordCount: 0,
                fullTranscript: ""
            )
        } else {
            var result = LiveSessionResult(
                sessionId: "",
                markdownFileURL: nil,
                audioArchiveURL: nil,
                sidecarURL: nil,
                duration: 0.0,
                wordCount: 0,
                fullTranscript: ""
            )
            processingQueue.sync { [weak self] in
                guard let self = self else { return }
                result = self.finalizeStopSync(
                    trailingFlushes: trailingFlushes,
                    engine: engine,
                    language: language,
                    stopGeneration: stopGeneration
                )
            }
            return result
        }
    }

    internal static func effectiveSpeakerCount(in segments: [TranscriptSegment]) -> Int {
        let validLabels = segments.compactMap { seg -> String? in
            guard !seg.flags.contains("suppressed_hallucination"),
                  TranscriptFormatter.shouldRenderInTranscript(seg),
                  let label = seg.speakerId,
                  !label.isEmpty,
                  label != "Remote" else {
                return nil
            }
            return label
        }
        return Set(validLabels).count
    }

    private static func computeSessionDuration(
        int16Count: Int,
        primaryAnchorSec: Double,
        segments: [TranscriptSegment],
        fallbackDuration: TimeInterval
    ) -> Double {
        let primaryTimelineEndSec = int16Count > 0 ? (primaryAnchorSec + Double(int16Count) / 16000.0) : 0.0
        let maxSegmentEndSec = Double(segments.map(\.t1).max() ?? 0) / 100.0
        let timelineMax = max(primaryTimelineEndSec, maxSegmentEndSec)
        return timelineMax > 0 ? timelineMax : fallbackDuration
    }

    private func finalizeStopSync(
        trailingFlushes: [PendingTrailingFlush],
        engine: (any WhisperTranscribing)?,
        language: String,
        stopGeneration: Int
    ) -> LiveSessionResult {
        commitPendingProvisionalSync()
        for flush in trailingFlushes {
            processTrailingChunkSync(
                flush: flush,
                engine: engine,
                language: language,
                stopGeneration: stopGeneration,
                commitProvisionalFirst: false
            )
        }

        stateLock.lock()
        let diarizeActive = self.isDiarizationActive
        let dualTrackActive = self.dualTrackSessionActive
        let primaryAnchorSec = self.currentPrimaryAnchorSecondsLocked()
        let int16s = self.sessionAudioBuffer
        let rawCommitted = self.committedSegments
        let rawTranslated = self.committedTranslatedSegments
        let writer = self.sessionWriter
        let trURL = writer?.translationMarkdownFileURL
        let fallbackDuration = sessionStartDate.map { Date().timeIntervalSince($0) } ?? elapsedTime
        stateLock.unlock()

        var finalSegments = rawCommitted
        let finalTranslated = rawTranslated
        if dualTrackActive {
            finalSegments = TranscriptFormatter.mergeSpeakers(
                transcriptSegments: rawCommitted,
                speakerSegments: [],
                isFinal: true
            )
        }

        let audioDuration = Self.computeSessionDuration(
            int16Count: int16s.count,
            primaryAnchorSec: primaryAnchorSec,
            segments: finalSegments,
            fallbackDuration: fallbackDuration
        )
        let writerResult = writer?.finishSession(duration: audioDuration)

        if dualTrackActive {
            do {
                try writer?.relabelSessionFiles(
                    segments: finalSegments,
                    translatedSegments: finalTranslated.isEmpty ? nil : finalTranslated,
                    duration: audioDuration
                )
            } catch {
                AppLogger.shared.error("Failed to rewrite dual-track session files in chronological order: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
            }
        }

 //: Write sidecar unconditionally for every Meeting Mode session
        var sidecarURL: URL? = nil
        do {
            let speakerCount = dualTrackActive ? Self.effectiveSpeakerCount(in: finalSegments) : nil
            sidecarURL = try writer?.writeSidecar(
                segments: finalSegments,
                duration: audioDuration,
                labelsFinal: !diarizeActive,
                stage2Status: diarizeActive ? "pending" : "skipped",
                speakerCount: speakerCount
            )
        } catch {
            AppLogger.shared.error("Failed to write sidecar: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
        }

        if let writer = writer, writer.isTemporaryAudio {
            let success = writer.cleanupTemporaryAudio()
            if !success {
                let msg = "Could not delete temporary audio file."
                DispatchQueue.main.async { [weak self] in
                    self?.onTemporaryAudioDeletionFailed?(msg)
                }
            }
        }

        return cleanupSessionState(
            writer: writer,
            writerResult: writerResult,
            trURL: trURL,
            sidecarURL: sidecarURL,
            finalSegments: finalSegments,
            finalTranslatedSegments: finalTranslated,
            duration: audioDuration
        )
    }

    private func stopStateSnapshot() -> (
        diarizeActive: Bool,
        dualTrackActive: Bool,
        primaryAnchorSec: Double,
        diarizer: (any SpeakerDiarizing)?,
        int16s: [Int16],
        rawCommitted: [TranscriptSegment],
        rawTranslated: [TranscriptSegment],
        writer: LiveSessionWriter?,
        trURL: URL?,
        fallbackDuration: TimeInterval
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let fallback = sessionStartDate.map { Date().timeIntervalSince($0) } ?? elapsedTime
        return (
            isDiarizationActive,
            dualTrackSessionActive,
            currentPrimaryAnchorSecondsLocked(),
            speakerDiarizer,
            sessionAudioBuffer,
            committedSegments,
            committedTranslatedSegments,
            sessionWriter,
            sessionWriter?.translationMarkdownFileURL,
            fallback
        )
    }

 ///Safely matches Stage 2 clusters against sessionLabeledIntervals under stateLock.
 ///Matches only against letters that passed the 10s gate; if fewer than 2 qualified letters exist,
 ///or if Stage 2 clusters overlap none, label by first appearance (Speaker A, Speaker B).
    private func matchStage2ClustersSync(segments: [SpeakerSegment]) -> [String: String] {
        stateLock.lock()
        defer { stateLock.unlock() }

        return TranscriptFormatter.matchStage2Clusters(
            segments: segments,
            sessionIntervals: self.sessionLabeledIntervals,
            nextSpeakerIndex: self.nextSpeakerIndex
        )
    }

    private func finalizeStop(
        trailingFlushes: [PendingTrailingFlush],
        engine: (any WhisperTranscribing)?,
        language: String,
        stopGeneration: Int,
        liveDiarizationTask: Task<Void, Never>?
    ) async -> LiveSessionResult {
        commitPendingProvisionalSync()
        for flush in trailingFlushes {
            processTrailingChunkSync(
                flush: flush,
                engine: engine,
                language: language,
                stopGeneration: stopGeneration,
                commitProvisionalFirst: false
            )
        }

 //Await in-flight live prefix diarization pass before Stage 2 starts
        _ = await liveDiarizationTask?.result

        let snapshot = stopStateSnapshot()
        let audioDuration = Self.computeSessionDuration(
            int16Count: snapshot.int16s.count,
            primaryAnchorSec: snapshot.primaryAnchorSec,
            segments: snapshot.rawCommitted,
            fallbackDuration: snapshot.fallbackDuration
        )

 //: Raw.md and -TR.md closed and fsync'd BEFORE Stage 2
        let writerResult = snapshot.writer?.finishSession(duration: audioDuration)

 //: Write immediate sidecar for every Meeting Mode session (labelsFinal: false if diarizing, true if not)
        var sidecarURL: URL? = nil
        let initialStatus = snapshot.diarizeActive ? "pending" : "skipped"
        do {
            sidecarURL = try snapshot.writer?.writeSidecar(
                segments: snapshot.rawCommitted,
                duration: audioDuration,
                labelsFinal: !snapshot.diarizeActive,
                stage2Status: initialStatus
            )
        } catch {
            AppLogger.shared.error("Failed to write initial sidecar: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
        }

        var finalSegments = snapshot.rawCommitted
        var finalTranslatedSegments = snapshot.rawTranslated
        var didRelabelFiles = false

        if snapshot.diarizeActive, let diarizer = snapshot.diarizer, !snapshot.int16s.isEmpty {
            let floatSamples = snapshot.int16s.map { Float($0) / 32767.0 }
            do {
                let rawStage2SpeakerSegments = try await diarizer.diarize(samples: floatSamples)
                let stage2SpeakerSegments: [SpeakerSegment]
                if snapshot.primaryAnchorSec > 0 {
                    stage2SpeakerSegments = rawStage2SpeakerSegments.map {
                        SpeakerSegment(
                            speakerId: $0.speakerId,
                            start: $0.start + snapshot.primaryAnchorSec,
                            end: $0.end + snapshot.primaryAnchorSec,
                            qualityScore: $0.qualityScore,
                            flags: $0.flags
                        )
                    }
                } else {
                    stage2SpeakerSegments = rawStage2SpeakerSegments
                }

                if !stage2SpeakerSegments.isEmpty {
 //Match Stage 2 clusters against session intervals to keep final letters matching live under stateLock
                    let stage2Map = self.matchStage2ClustersSync(segments: stage2SpeakerSegments)
                    finalSegments = TranscriptFormatter.mergeSpeakers(
                        transcriptSegments: snapshot.rawCommitted,
                        speakerSegments: stage2SpeakerSegments,
                        speakerMap: stage2Map,
                        isFinal: true
                    )
                    if !snapshot.rawTranslated.isEmpty {
                        finalTranslatedSegments = TranscriptFormatter.mergeSpeakers(
                            transcriptSegments: snapshot.rawTranslated,
                            speakerSegments: stage2SpeakerSegments,
                            speakerMap: stage2Map,
                            isFinal: true
                        )
                    }
                    try snapshot.writer?.relabelSessionFiles(
                        segments: finalSegments,
                        translatedSegments: finalTranslatedSegments.isEmpty ? nil : finalTranslatedSegments,
                        duration: audioDuration
                    )
                    didRelabelFiles = true
                    var clusterDurations: [String: Double] = [:]
                    for seg in stage2SpeakerSegments {
                        let dur = max(0.0, seg.end - seg.start)
                        clusterDurations[seg.speakerId, default: 0.0] += dur
                    }
                    let speakerCount = Self.effectiveSpeakerCount(in: finalSegments)
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: true,
                        stage2Status: "ok",
                        speakerCount: speakerCount,
                        stage2ClusterDurations: clusterDurations
                    )
                    let durStr = clusterDurations.map { "\($0.key): \(String(format: "%.1f", $0.value))s" }.sorted().joined(separator: ", ")
                    AppLogger.shared.info("Stage 2 completed: \(speakerCount) speaker(s) (\(durStr))", subsystem: "Diarization")
                } else {
 //Stage 2 returned empty: run pinned-mic isFinal shield and mark sidecar as stage2Status: "empty"
                    if snapshot.dualTrackActive {
                        finalSegments = TranscriptFormatter.mergeSpeakers(
                            transcriptSegments: finalSegments,
                            speakerSegments: [],
                            isFinal: true
                        )
                    }
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: false,
                        stage2Status: "empty",
                        speakerCount: Self.effectiveSpeakerCount(in: finalSegments)
                    )
                }
            } catch {
                AppLogger.shared.error("Stage 2 full-session diarization relabel pass failed: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
                if snapshot.dualTrackActive {
                    finalSegments = TranscriptFormatter.mergeSpeakers(
                        transcriptSegments: finalSegments,
                        speakerSegments: [],
                        isFinal: true
                    )
                }
                do {
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: false,
                        stage2Status: "failed",
                        speakerCount: snapshot.dualTrackActive ? Self.effectiveSpeakerCount(in: finalSegments) : nil
                    )
                } catch {
                    AppLogger.shared.error("Failed to write fallback final sidecar: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
                }
            }
        }

        if snapshot.dualTrackActive && !didRelabelFiles {
            if !snapshot.diarizeActive {
                finalSegments = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: finalSegments,
                    speakerSegments: [],
                    isFinal: true
                )
            }
            do {
                try snapshot.writer?.relabelSessionFiles(
                    segments: finalSegments,
                    translatedSegments: finalTranslatedSegments.isEmpty ? nil : finalTranslatedSegments,
                    duration: audioDuration
                )
            } catch {
                AppLogger.shared.error("Failed to rewrite dual-track session files in chronological order: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
            }
            if !snapshot.diarizeActive {
                do {
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: true,
                        stage2Status: "skipped",
                        speakerCount: Self.effectiveSpeakerCount(in: finalSegments)
                    )
                } catch {
                    AppLogger.shared.error("Failed to update final dual-track sidecar: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
                }
            }
        }

        if let writer = snapshot.writer, writer.isTemporaryAudio {
            let success = writer.cleanupTemporaryAudio()
            if !success {
                let msg = "Could not delete temporary audio file."
                DispatchQueue.main.async { [weak self] in
                    self?.onTemporaryAudioDeletionFailed?(msg)
                }
            }
        }

        return cleanupSessionState(
            writer: snapshot.writer,
            writerResult: writerResult,
            trURL: snapshot.trURL,
            sidecarURL: sidecarURL,
            finalSegments: finalSegments,
            finalTranslatedSegments: finalTranslatedSegments,
            duration: audioDuration
        )
    }

    internal static func buildAttributedTrackSegments(
        rawSegments: [TranscriptSegment],
        rawPhrase: String,
        cleanPhrase: String,
        translatedPhrase: String? = nil,
        chunkStartCs: Int64,
        dedupClampCs: Int64,
        trackKind: AudioTrackKind,
        primarySourceMode: AudioInputMode,
        dualTrackSessionActive: Bool,
        isDiarizationActive: Bool
    ) -> (segments: [TranscriptSegment], translatedSegments: [TranscriptSegment]?) {
        let effectiveSource: AudioInputMode = (trackKind == .secondaryMic) ? .microphone : primarySourceMode
        let initialSpeakerId: String?
        let extraFlags: [String]
        switch trackKind {
        case .secondaryMic:
            initialSpeakerId = "You"
            extraFlags = ["pinned_local_speaker"]
        case .primary:
            initialSpeakerId = (dualTrackSessionActive && !isDiarizationActive && primarySourceMode == .systemAudio) ? "Remote" : nil
            extraFlags = []
        }

        let trimmed = trimLeadingOverlapFromSegments(
            segments: rawSegments,
            rawPhrase: rawPhrase,
            cleanPhrase: cleanPhrase,
            chunkStartCs: chunkStartCs,
            dedupClampCs: dedupClampCs,
            source: effectiveSource
        )

        let attributed = trimmed.map { seg -> TranscriptSegment in
            var flags = seg.flags
            for flag in extraFlags where !flags.contains(flag) {
                flags.append(flag)
            }
            return TranscriptSegment(
                text: seg.text,
                t0: seg.t0,
                t1: seg.t1,
                speakerId: initialSpeakerId ?? seg.speakerId,
                qualityScore: (trackKind == .secondaryMic) ? nil : seg.qualityScore,
                flags: flags,
                source: effectiveSource,
                noSpeechProb: seg.noSpeechProb
            )
        }

        var transSegs: [TranscriptSegment]? = nil
        if let trans = translatedPhrase, !trans.isEmpty {
            let t0 = attributed.first?.t0 ?? chunkStartCs
            let t1 = attributed.last?.t1 ?? chunkStartCs
            let probs = attributed.compactMap(\.noSpeechProb)
            let avgNoSpeech: Float? = probs.isEmpty ? nil : (probs.reduce(0, +) / Float(probs.count))
            transSegs = [TranscriptSegment(
                text: trans,
                t0: t0,
                t1: t1,
                speakerId: initialSpeakerId,
                qualityScore: nil,
                flags: extraFlags,
                source: effectiveSource,
                noSpeechProb: avgNoSpeech
            )]
        }

        return (attributed, transSegs)
    }

    internal static func insertSegmentsChronologically(
        _ newSegments: [TranscriptSegment],
        into list: inout [TranscriptSegment]
    ) {
        for seg in newSegments {
            var idx = list.count
            while idx > 0 && list[idx - 1].t0 > seg.t0 {
                idx -= 1
            }
            list.insert(seg, at: idx)
        }
    }

    private static func lastRemoteSpeakerId(in segments: [TranscriptSegment]) -> String? {
        segments.last(where: { !$0.flags.contains("pinned_local_speaker") })?.speakerId
    }

    private func priorPhraseLocked(for trackKind: AudioTrackKind) -> String {
        if pendingProvisionalTrack == trackKind,
           let pending = pendingProvisionalPhrase,
           !pending.isEmpty {
            let pendingRenderable = pendingProvisionalSegments.map { segs in
                segs.isEmpty || segs.contains(where: TranscriptFormatter.shouldRenderInTranscript)
            } ?? true
            if pendingRenderable {
                return pending
            }
        }
        return (trackKind == .primary) ? primaryTrack.lastCommittedPhrase : secondaryMicTrack.lastCommittedPhrase
    }

    private func rollingWordsLocked(for trackKind: AudioTrackKind) -> [String] {
        (trackKind == .primary) ? primaryTrack.rollingWords : secondaryMicTrack.rollingWords
    }

    private func clearRollingWordsLocked(for trackKind: AudioTrackKind) {
        if trackKind == .primary {
            primaryTrack.rollingWords.removeAll()
        } else {
            secondaryMicTrack.rollingWords.removeAll()
        }
    }

    private func processTrailingChunkSync(
        flush: PendingTrailingFlush,
        engine: (any WhisperTranscribing)?,
        language: String,
        stopGeneration: Int,
        commitProvisionalFirst: Bool = true
    ) {
        if commitProvisionalFirst {
            commitPendingProvisionalSync()
        }

        let trailingChunk = flush.chunk
        guard trailingChunk.samples.count >= 4800, let engine = engine else {
            return
        }

        let trailing = trailingChunk.samples
        let chunkStartCs = flush.chunkStartCs
        let chunkDurationSec = Double(trailing.count) / 16000.0
        let chunkDurationCs = Int64(round(chunkDurationSec * 100.0))
        let overlapSec = min(ringBufferConfig.overlapDuration, chunkDurationSec)
        let dedupClampCs = chunkStartCs + Int64(round(overlapSec * 100.0))

        let trailingRms = AudioMetering.calculate(trailing).rms
        guard trailingRms >= 0.002 else {
            AppLogger.shared.debug("Skipping trailing audio buffer below acoustic threshold (rms: \(String(format: "%.5f", trailingRms))).", subsystem: "LiveStreaming")
            return
        }

        let shouldRejectTrailingOutro: (String) -> Bool = { text in
            if flush.trackKind == .secondaryMic {
                return trailingRms < 0.003 && WhisperEngine.isStandaloneOutroPhrase(text)
            }
            return WhisperEngine.isStandaloneOutroPhrase(text)
        }

        do {
            if activeConfig.translationEnabled {
                let (orig, trans, detected, pass1NoSpeechProb) = try engine.transcribeDualPass(
                    samples: trailing,
                    initialPrompt: flush.prompt,
                    language: language
                )
                if let d = detected {
                    DispatchQueue.main.async { self.detectedLanguage = d }
                }
                if !orig.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(orig) && !shouldRejectTrailingOutro(orig) {
                    stateLock.lock()
                    let stillCurrent = (self.sessionGeneration == stopGeneration)
                    let priorForTrailing = self.priorPhraseLocked(for: flush.trackKind)
                    let currentSourceMode = self.activeAudioSource?.mode ?? self.activeConfig.audioInputMode
                    let dualActive = self.dualTrackSessionActive
                    let diarizeActive = self.isDiarizationActive
                    stateLock.unlock()
                    if stillCurrent {
                        let cleanTrailing = LiveStreamingCoordinator.deduplicateOverlap(incoming: orig, prior: priorForTrailing)
                        if !cleanTrailing.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanTrailing) && !shouldRejectTrailingOutro(cleanTrailing) {
                            let rawSegments = [TranscriptSegment(
                                text: orig,
                                t0: 0,
                                t1: chunkDurationCs,
                                noSpeechProb: pass1NoSpeechProb
                            )]
                            let (sessionSegs, transSegs) = Self.buildAttributedTrackSegments(
                                rawSegments: rawSegments,
                                rawPhrase: orig,
                                cleanPhrase: cleanTrailing,
                                translatedPhrase: trans.isEmpty ? nil : trans,
                                chunkStartCs: chunkStartCs,
                                dedupClampCs: dedupClampCs,
                                trackKind: flush.trackKind,
                                primarySourceMode: currentSourceMode,
                                dualTrackSessionActive: dualActive,
                                isDiarizationActive: diarizeActive
                            )
                            let canContributeTrailing = (trailingRms >= 0.002 && (pass1NoSpeechProb ?? 0.0) < 0.40)
                            commitPhrase(
                                cleanTrailing,
                                segments: sessionSegs,
                                translatedPhrase: trans.isEmpty ? nil : trans,
                                translatedSegments: transSegs,
                                trackKind: flush.trackKind,
                                canContributeToPrompt: canContributeTrailing
                            )
                        }
                    }
                }
            } else {
                let segments = try engine.transcribeSegments(
                    samples: trailing,
                    initialPrompt: flush.prompt,
                    language: language
                )
                let phrase = segments.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !phrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(phrase) && !shouldRejectTrailingOutro(phrase) {
                    stateLock.lock()
                    let stillCurrent = (self.sessionGeneration == stopGeneration)
                    let priorForTrailing = self.priorPhraseLocked(for: flush.trackKind)
                    let currentSourceMode = self.activeAudioSource?.mode ?? self.activeConfig.audioInputMode
                    let dualActive = self.dualTrackSessionActive
                    let diarizeActive = self.isDiarizationActive
                    stateLock.unlock()
                    if stillCurrent {
                        let cleanTrailing = LiveStreamingCoordinator.deduplicateOverlap(incoming: phrase, prior: priorForTrailing)
                        if !cleanTrailing.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanTrailing) && !shouldRejectTrailingOutro(cleanTrailing) {
                            let (sessionSegments, _) = Self.buildAttributedTrackSegments(
                                rawSegments: segments,
                                rawPhrase: phrase,
                                cleanPhrase: cleanTrailing,
                                translatedPhrase: nil,
                                chunkStartCs: chunkStartCs,
                                dedupClampCs: dedupClampCs,
                                trackKind: flush.trackKind,
                                primarySourceMode: currentSourceMode,
                                dualTrackSessionActive: dualActive,
                                isDiarizationActive: diarizeActive
                            )
                            let probs = segments.compactMap { $0.noSpeechProb }
                            let avgNoSpeech: Float = probs.isEmpty ? 0.0 : (probs.reduce(0, +) / Float(probs.count))
                            let canContributeTrailing = (trailingRms >= 0.002 && avgNoSpeech < 0.40)
                            commitPhrase(
                                cleanTrailing,
                                segments: sessionSegments,
                                trackKind: flush.trackKind,
                                canContributeToPrompt: canContributeTrailing
                            )
                        }
                    }
                }
            }
        } catch {
            AppLogger.shared.error("Trailing chunk transcription failed: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
        }
    }

    private func cleanupSessionState(
        writer: LiveSessionWriter?,
        writerResult: (markdownURL: URL?, audioURL: URL?)?,
        trURL: URL?,
        sidecarURL: URL?,
        finalSegments: [TranscriptSegment],
        finalTranslatedSegments: [TranscriptSegment],
        duration: TimeInterval
    ) -> LiveSessionResult {
 //Re-acquire stateLock to safely update state and reset references
        stateLock.lock()
        defer { stateLock.unlock() }

        self.committedSegments = finalSegments
        self.completedTranscript = TranscriptFormatter.format(segments: finalSegments)
        if !finalTranslatedSegments.isEmpty {
            self.committedTranslatedSegments = finalTranslatedSegments
            self.completedTranslatedTranscript = TranscriptFormatter.format(segments: finalTranslatedSegments)
        }

        let fullText = self.completedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalWords = fullText.split { $0.isWhitespace }.count

        let result = LiveSessionResult(
            sessionId: writer?.sessionId ?? "",
            markdownFileURL: writerResult?.markdownURL,
            translationMarkdownFileURL: trURL,
            audioArchiveURL: (writer?.isTemporaryAudio == true) ? nil : writerResult?.audioURL,
            sidecarURL: sidecarURL,
            duration: duration,
            wordCount: totalWords,
            fullTranscript: fullText
        )

 //Persistent Safety Log: append completed live transcript to transcripts.log
        if !fullText.isEmpty {
            var logEntry = fullText
            let transText = self.completedTranslatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !transText.isEmpty {
                logEntry += "\n\nTRANSLATION (EN):\n\(transText)"
            }
            TranscriptSafetyLog.shared.append(
                text: logEntry,
                mode: "live-streaming",
                duration: duration
            )
        }

 //Transparency Check: if 0 words transcribed, alert user why session produced no text
        if totalWords == 0 {
            let alertMsg = "⚠️ Didn't catch any speech — stopped recording to protect privacy."
            AppLogger.shared.info(alertMsg, subsystem: "LiveStreaming")
            DispatchQueue.main.async { [weak self] in
                self?.transparencyAlert = alertMsg
                self?.onTransparencyAlert?(alertMsg)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.transparencyAlert = nil
                self?.onTransparencyAlert?(nil)
            }
        }

 //Reset state & release memory buffers
        self.sessionWriter = nil
        self.sessionAudioBuffer.removeAll(keepingCapacity: false)
        self.isSessionAudioCapExceeded = false
        self.hasFired350Warning = false
        self.latestSpeakerSegments.removeAll()
        self.sessionSpeakerMap.removeAll()
        self.sessionLabeledIntervals.removeAll()
        self.nextSpeakerIndex = 0
        self.lastAttributedSpeakerCount = 0
        self.consecutiveLowerCountPasses = 0
        self.lastAttributedPrefixEnd = 0.0
        self.latestFoldedClusters.removeAll()
        self.diarizedPrefixEnd = 0.0
        self.lastDiarizationDuration = 0.0
        self.sessionOriginUptimeNs = nil
        self.dualTrackSessionActive = false
        self.resetTrackStateLocked(&self.primaryTrack, armCueGuard: false)
        self.resetTrackStateLocked(&self.secondaryMicTrack, armCueGuard: false)
        self.activeWhisperEngine = nil
        self.activeAudioSource = nil
        self.activeSecondaryMicSource = nil
        self.pendingSecondaryMicSource = nil
        self.pendingProvisionalTrack = .primary
        self.provisionalGeneration &+= 1
        self.pendingProvisionalPhrase = nil
        self.pendingProvisionalTranslatedPhrase = nil
        self.pendingProvisionalSegments = nil
        self.pendingProvisionalTranslatedSegments = nil
        self.committedSegments = []
        self.committedTranslatedSegments = []
        self.completedTranscript = ""
        self.completedTranslatedTranscript = ""

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isStreaming = false
            self.chunkState = .idle
            self.interimPhrase = ""
            self.translatedInterimPhrase = ""
            self.sessionTranslationMarkdownURL = nil
            self.isSecondaryMicActive = false
            self.secondaryMicStatus = nil
            self.onSecondaryMicStatusChanged?(nil)
        }

        AppLogger.shared.info("Live streaming session ended [Duration: \(String(format: "%.1f", duration))s, Words: \(totalWords)]", subsystem: "LiveStreaming")
        return result
    }

 ///Discards the current streaming session without saving or finalizing.
 ///Immediately halts capture, purges the ring buffer, and deletes partial session files from disk.
    public func discardStreaming() {
        stateLock.lock()

        guard streamingActive else {
            stateLock.unlock()
            AppLogger.shared.debug("discardStreaming() called while not actively streaming; ignoring.", subsystem: "LiveStreaming")
            return
        }
        streamingActive = false
        sessionGeneration += 1
        switchGeneration &+= 1
        awaitingFirstAudioAfterSwitch = false
        previousSourceForFallback = nil

 //1. Capture all audio sources to stop asynchronously after releasing stateLock
        let sourcesToStop: [any AudioInputSource] = [
            activeAudioSource,
            activeSecondaryMicSource,
            pendingSecondaryMicSource,
            pendingSwitchSource,
            pendingRollbackSource
        ].compactMap { $0 }
        activeSecondaryMicSource = nil
        pendingSecondaryMicSource = nil
        pendingSwitchSource = nil
        pendingSwitchGeneration = 0
        pendingRollbackSource = nil
        pendingRollbackGeneration = 0

 //2. Stop timers and background tasks
        stopDurationTimer()
        diarizationTask?.cancel()
        diarizationTask = nil
        latestSpeakerSegments.removeAll()
        lastDiarizationDuration = 0.0
        DispatchQueue.main.async { [weak self] in
            self?.provisionalCommitTimer?.invalidate()
            self?.provisionalCommitTimer = nil
        }

 //3. Discard session writer (purges files)
        sessionWriter?.discardSession()
        sessionWriter = nil
        completedTranscript = ""
        completedTranslatedTranscript = ""
        pendingProvisionalTrack = .primary
        provisionalGeneration &+= 1
        pendingProvisionalPhrase = nil
        pendingProvisionalTranslatedPhrase = nil
        pendingProvisionalSegments = nil
        pendingProvisionalTranslatedSegments = nil
        committedSegments = []
        committedTranslatedSegments = []
        pendingProvisionalCanContributeToPrompt = false

 //4. Purge ring buffers and active engine references
        sessionAudioBuffer.removeAll(keepingCapacity: false)
        isSessionAudioCapExceeded = false
        hasFired350Warning = false
        sessionSpeakerMap.removeAll()
        sessionLabeledIntervals.removeAll()
        nextSpeakerIndex = 0
        diarizedPrefixEnd = 0.0
        sessionOriginUptimeNs = nil
        dualTrackSessionActive = false
        resetTrackStateLocked(&primaryTrack, armCueGuard: false)
        resetTrackStateLocked(&secondaryMicTrack, armCueGuard: false)
        activeWhisperEngine = nil
        activeAudioSource = nil

        stateLock.unlock()
        detachAndStopSourcesAsync(sourcesToStop)

 //5. Reset UI Published state
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isStreaming = false
            self.currentTranscript = ""
            self.interimPhrase = ""
            self.currentTranslatedTranscript = ""
            self.translatedInterimPhrase = ""
            self.detectedLanguage = nil
            self.elapsedTime = 0.0
            self.chunkState = .idle
            self.sessionMarkdownURL = nil
            self.sessionTranslationMarkdownURL = nil
            self.sessionAudioArchiveURL = nil
            self.transparencyAlert = nil
            self.onTransparencyAlert?(nil)
            self.isSecondaryMicActive = false
            self.secondaryMicStatus = nil
            self.onSecondaryMicStatusChanged?(nil)
        }

        AppLogger.shared.info("Live streaming session discarded by user (Cancel) — all in-progress files deleted.", subsystem: "LiveStreaming")
    }

 //MARK: - Audio Processing Pipeline

    private func handleIncomingSamples(_ samples: [Float], trackKind: AudioTrackKind) {
        guard !samples.isEmpty else { return }

        let nowNs = uptimeNanosecondsProvider()
        let bufferDurationNs = UInt64(max(0.0, Double(samples.count) / 16000.0 * 1_000_000_000.0))
        let firstSampleNs = nowNs >= bufferDurationNs ? (nowNs - bufferDurationNs) : 0

        if trackKind == .primary {
            DispatchQueue.main.async { [weak self] in
                self?.onAudioReceived?()
            }
        }

        let int16s: [Int16] = (trackKind == .primary) ? samples.map { sample in
            Int16(max(-32768.0, min(32767.0, round(sample * 32767.0))))
        } : []

        stateLock.lock()
        let active = streamingActive
        let writer = (trackKind == .primary) ? sessionWriter : nil
        var trackAnchorCs: Int64 = 0
        var trackGeneration: Int = 0
        let targetRingBuffer: AudioRingBuffer = (trackKind == .primary) ? primaryTrack.ringBuffer : secondaryMicTrack.ringBuffer

        if active {
            if sessionOriginUptimeNs == nil {
                sessionOriginUptimeNs = firstSampleNs
            }
            let originNs = sessionOriginUptimeNs ?? firstSampleNs
            let clampedFirstNs = max(originNs, firstSampleNs)

            if trackKind == .primary {
                if primaryTrack.firstSampleOriginNs == nil {
                    primaryTrack.firstSampleOriginNs = clampedFirstNs
                }
                trackGeneration = primaryTrack.generation
                trackAnchorCs = currentTrackAnchorCsLocked(for: .primary)

                if awaitingFirstAudioAfterSwitch {
                    let (rms, peak) = AudioMetering.calculate(samples)
                    if peak > 0.0001 || rms > 0.0001 {
                        awaitingFirstAudioAfterSwitch = false
                        previousSourceForFallback = nil
                    }
                }
                if sessionAudioBuffer.count + int16s.count <= sessionAudioBufferCap {
                    sessionAudioBuffer.append(contentsOf: int16s)
                } else if !isSessionAudioCapExceeded {
                    isSessionAudioCapExceeded = true
                    AppLogger.shared.warn("Meeting Mode session audio exceeded RAM cap (\(sessionAudioBuffer.count) samples). Live speaker labels paused; speaker labels cover the first 4h.", subsystem: "LiveStreaming")
                    DispatchQueue.main.async { [weak self] in
                        self?.onSessionAudioCapReached?()
                    }
                }

 //Check 3:50 warning condition (13,800s @ 16kHz = 220,800,000 samples)
                if !hasFired350Warning && sessionAudioBuffer.count >= 220_800_000 {
                    hasFired350Warning = true
                    AppLogger.shared.warn("Meeting Mode session approaching 4h limit (3:50:00). Live labels will pause at 4h.", subsystem: "LiveStreaming")
                    DispatchQueue.main.async { [weak self] in
                        self?.onSessionAudioWarning?()
                    }
                }
            } else {
                if secondaryMicTrack.firstSampleOriginNs == nil {
                    secondaryMicTrack.firstSampleOriginNs = clampedFirstNs
                }
                trackGeneration = secondaryMicTrack.generation
                trackAnchorCs = currentTrackAnchorCsLocked(for: .secondaryMic)
            }
        }
        stateLock.unlock()

        guard active else { return }

 //Write raw audio samples to archive sink if enabled (primary track only)
        writer?.appendAudioSamples(samples)

 //Append to track ring buffer and detect dynamic pauses
        if let chunk = targetRingBuffer.appendChunk(samples: samples) {
            dispatchChunkToWhisper(chunk, trackKind: trackKind, trackAnchorCs: trackAnchorCs, trackGeneration: trackGeneration)
        }
    }

    private func dispatchChunkToWhisper(
        _ chunk: AudioRingBuffer.Chunk,
        trackKind: AudioTrackKind = .primary,
        trackAnchorCs: Int64 = 0,
        trackGeneration: Int = 0
    ) {
        let chunkSamples = chunk.samples
        let chunkStartSample = chunk.startSample
        let chunkRMS = AudioMetering.calculate(chunkSamples).rms
        guard chunkRMS >= 0.002 else {
            AppLogger.shared.debug("Dropping non-speech audio chunk with sub-floor energy (rms: \(String(format: "%.5f", chunkRMS))).", subsystem: "LiveStreaming")
            return
        }

        let chunkStartCs = trackAnchorCs + Int64(round(Double(chunkStartSample) / 160.0))
        let chunkDurationSec = Double(chunkSamples.count) / 16000.0
        let chunkDurationCs = Int64(round(chunkDurationSec * 100.0))
        let overlapSec = min(ringBufferConfig.overlapDuration, chunkDurationSec)
        let dedupClampCs = chunkStartCs + Int64(round(overlapSec * 100.0))

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.chunkState = .transcribing
 //Keep existing buffering text on the provisional buffer line if present,
 //appending a trailing '···' to signal active GPU processing without clearing text.
 //If no text has buffered yet, show '···' directly.
            if !self.interimPhrase.isEmpty && self.interimPhrase != "···" {
                if !self.interimPhrase.hasSuffix("···") {
                    self.interimPhrase = self.interimPhrase + " ···"
                }
            } else {
                self.interimPhrase = "···"
            }

            if self.isTranslationEnabled {
                if !self.translatedInterimPhrase.isEmpty && self.translatedInterimPhrase != "···" {
                    if !self.translatedInterimPhrase.hasSuffix("···") {
                        self.translatedInterimPhrase = self.translatedInterimPhrase + " ···"
                    }
                } else {
                    self.translatedInterimPhrase = "···"
                }
            }
        }

        stateLock.lock()
        let active = self.streamingActive
        let engine = self.activeWhisperEngine
        let dispatchedGeneration = self.sessionGeneration
        let prompt = buildInitialPrompt(for: trackKind)
        let language = activeConfig.language
        let translationEnabled = activeConfig.translationEnabled
        stateLock.unlock()

        guard active, let engine = engine else { return }

        processingQueue.async { [weak self] in
            guard let self = self else { return }

            do {
                if translationEnabled {
 //& 6.1.4: Shared-encoder dual-pass decode (Pass 1: transcribe, Pass 2: translate to English)
                    let (rawPhrase, rawTranslated, detectedLang, pass1NoSpeechProb) = try engine.transcribeDualPass(
                        samples: chunkSamples,
                        initialPrompt: prompt,
                        language: language
                    )

                    if let detected = detectedLang {
                        DispatchQueue.main.async { [weak self] in
                            self?.detectedLanguage = detected
                        }
                    }

                    let chunkRms = AudioMetering.calculate(chunkSamples).rms
                    if !rawPhrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(rawPhrase) && !(chunkRms < 0.003 && WhisperEngine.isStandaloneOutroPhrase(rawPhrase)) {
                        self.stateLock.lock()
                        let currentTrackGen = (trackKind == .primary) ? self.primaryTrack.generation : self.secondaryMicTrack.generation
                        let stillCurrentGeneration = (self.sessionGeneration == dispatchedGeneration && currentTrackGen == trackGeneration)
                        let prior = self.priorPhraseLocked(for: trackKind)
                        let currentSourceMode = self.activeAudioSource?.mode ?? self.activeConfig.audioInputMode
                        let currentRolling = self.rollingWordsLocked(for: trackKind)
                        let dualActive = self.dualTrackSessionActive
                        let diarizeActive = self.isDiarizationActive
                        self.stateLock.unlock()

                        if stillCurrentGeneration {
                            let cleanPhrase = LiveStreamingCoordinator.deduplicateOverlap(incoming: rawPhrase, prior: prior)
                            let isLowConfidence = (chunkRms < 0.002 || (pass1NoSpeechProb ?? 0.0) >= 0.40)
                            let isLoop = LiveStreamingCoordinator.isRepetitionLoop(
                                incoming: cleanPhrase,
                                rollingWords: currentRolling,
                                isLowConfidence: isLowConfidence
                            )

                            if isLoop {
                                AppLogger.shared.warn("Meeting Mode repetition loop detected; dropping repeating chunk '\(cleanPhrase)' and clearing rolling prompt", subsystem: "LiveStreaming")
                                self.stateLock.lock()
                                self.clearRollingWordsLocked(for: trackKind)
                                self.stateLock.unlock()
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else { return }
                                    self.interimPhrase = ""
                                    self.translatedInterimPhrase = ""
                                }
                            } else if !cleanPhrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanPhrase) {
                                let rawSegments = [TranscriptSegment(
                                    text: rawPhrase,
                                    t0: 0,
                                    t1: chunkDurationCs,
                                    noSpeechProb: pass1NoSpeechProb
                                )]
                                let (sessionSegs, transSegs) = Self.buildAttributedTrackSegments(
                                    rawSegments: rawSegments,
                                    rawPhrase: rawPhrase,
                                    cleanPhrase: cleanPhrase,
                                    translatedPhrase: rawTranslated.isEmpty ? nil : rawTranslated,
                                    chunkStartCs: chunkStartCs,
                                    dedupClampCs: dedupClampCs,
                                    trackKind: trackKind,
                                    primarySourceMode: currentSourceMode,
                                    dualTrackSessionActive: dualActive,
                                    isDiarizationActive: diarizeActive
                                )
                                let canContribute = !isLowConfidence
                                self.stageProvisionalPhrase(
                                    cleanPhrase,
                                    segments: sessionSegs,
                                    translatedPhrase: rawTranslated.isEmpty ? nil : rawTranslated,
                                    translatedSegments: transSegs,
                                    trackKind: trackKind,
                                    canContributeToPrompt: canContribute
                                )
                            } else {
                                AppLogger.shared.debug("Dropping fully-echoed prompt chunk: '\(rawPhrase)'", subsystem: "LiveStreaming")
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else { return }
                                    if let pending = self.pendingProvisionalPhrase, !pending.isEmpty {
                                        self.interimPhrase = pending
                                    } else {
                                        self.interimPhrase = ""
                                    }
                                    if let pendingTrans = self.pendingProvisionalTranslatedPhrase, !pendingTrans.isEmpty {
                                        self.translatedInterimPhrase = pendingTrans
                                    } else {
                                        self.translatedInterimPhrase = ""
                                    }
                                }
                            }
                        } else {
                            AppLogger.shared.debug("Dropping stale chunk committed after session discard/restart (generation mismatch).", subsystem: "LiveStreaming")
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self else { return }
                            if let pending = self.pendingProvisionalPhrase, !pending.isEmpty {
                                self.interimPhrase = pending
                            } else {
                                self.interimPhrase = ""
                            }
                            if let pendingTrans = self.pendingProvisionalTranslatedPhrase, !pendingTrans.isEmpty {
                                self.translatedInterimPhrase = pendingTrans
                            } else {
                                self.translatedInterimPhrase = ""
                            }
                        }
                    }
                } else {
                    let segments = try engine.transcribeSegments(
                        samples: chunkSamples,
                        initialPrompt: prompt,
                        language: language
                    )

                    let rawPhrase = segments.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                    let chunkRms = AudioMetering.calculate(chunkSamples).rms
                    if !rawPhrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(rawPhrase) && !(chunkRms < 0.003 && WhisperEngine.isStandaloneOutroPhrase(rawPhrase)) {
 //Re-check the generation *after* the (potentially slow) GPU call: if the
 //session was discarded while this chunk was in flight, sessionGeneration
 //has moved on and this straggler must not resurrect stale UI/transcript
 //state.
                        self.stateLock.lock()
                        let currentTrackGen = (trackKind == .primary) ? self.primaryTrack.generation : self.secondaryMicTrack.generation
                        let stillCurrentGeneration = (self.sessionGeneration == dispatchedGeneration && currentTrackGen == trackGeneration)
                        let prior = self.priorPhraseLocked(for: trackKind)
                        let currentSourceMode = self.activeAudioSource?.mode ?? self.activeConfig.audioInputMode
                        let currentRolling = self.rollingWordsLocked(for: trackKind)
                        let dualActive = self.dualTrackSessionActive
                        let diarizeActive = self.isDiarizationActive
                        self.stateLock.unlock()

                        if stillCurrentGeneration {
 //De-duplicate incoming text against the track's provisional / last committed phrase:
 //strips echoed initial_prompt repetition before text reaches UI or disk.
                            let cleanPhrase = LiveStreamingCoordinator.deduplicateOverlap(incoming: rawPhrase, prior: prior)
                            let probs = segments.compactMap { $0.noSpeechProb }
                            let avgNoSpeechProb: Float = probs.isEmpty ? 0.0 : probs.reduce(0, +) / Float(probs.count)
                            let isLowConfidence = (chunkRms < 0.002 || avgNoSpeechProb >= 0.40)
                            let isLoop = LiveStreamingCoordinator.isRepetitionLoop(
                                incoming: cleanPhrase,
                                rollingWords: currentRolling,
                                isLowConfidence: isLowConfidence
                            )

                            if isLoop {
                                AppLogger.shared.warn("Meeting Mode repetition loop detected; dropping repeating chunk '\(cleanPhrase)' and clearing rolling prompt", subsystem: "LiveStreaming")
                                self.stateLock.lock()
                                self.clearRollingWordsLocked(for: trackKind)
                                self.stateLock.unlock()
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else { return }
                                    self.interimPhrase = ""
                                }
                            } else if !cleanPhrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanPhrase) {
                                let (sessionSegments, _) = Self.buildAttributedTrackSegments(
                                    rawSegments: segments,
                                    rawPhrase: rawPhrase,
                                    cleanPhrase: cleanPhrase,
                                    translatedPhrase: nil,
                                    chunkStartCs: chunkStartCs,
                                    dedupClampCs: dedupClampCs,
                                    trackKind: trackKind,
                                    primarySourceMode: currentSourceMode,
                                    dualTrackSessionActive: dualActive,
                                    isDiarizationActive: diarizeActive
                                )
                                let canContribute = !isLowConfidence
                                self.stageProvisionalPhrase(
                                    cleanPhrase,
                                    segments: sessionSegments,
                                    trackKind: trackKind,
                                    canContributeToPrompt: canContribute
                                )
                            } else {
                                AppLogger.shared.debug("Dropping fully-echoed prompt chunk: '\(rawPhrase)'", subsystem: "LiveStreaming")
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else { return }
                                    if let pending = self.pendingProvisionalPhrase, !pending.isEmpty {
                                        self.interimPhrase = pending
                                    } else {
                                        self.interimPhrase = ""
                                    }
                                }
                            }
                        } else {
                            AppLogger.shared.debug("Dropping stale chunk committed after session discard/restart (generation mismatch).", subsystem: "LiveStreaming")
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self else { return }
                            if let pending = self.pendingProvisionalPhrase, !pending.isEmpty {
                                self.interimPhrase = pending
                            } else {
                                self.interimPhrase = ""
                            }
                        }
                    }
                }
            } catch {
                AppLogger.shared.error("Live chunk transcription failed: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isStreaming else { return }
                self.chunkState = .buffering
            }
        }
    }

 ///Stages an incoming transcribed phrase into the provisional buffer (`interimPhrase`)
 ///and optional translated phrase into `translatedInterimPhrase`
 ///so the user can read it in the HUD before it becomes official history.
 ///Promotes any previous provisional phrase to the official transcript.
    private func stageProvisionalPhrase(
        _ phrase: String,
        segments: [TranscriptSegment] = [],
        translatedPhrase: String? = nil,
        translatedSegments: [TranscriptSegment]? = nil,
        trackKind: AudioTrackKind = .primary,
        canContributeToPrompt: Bool = true
    ) {
        stateLock.lock()
        let active = streamingActive
        stateLock.unlock()
        guard active else { return }

 //1. Promote previous provisional phrase synchronously so back-to-back chunks on processingQueue
 //immediately see their track's committed prior phrase and rolling prompt words.
        commitPendingProvisionalSync()

 //2. Stage new phrase as provisional under stateLock with a generation token.
        stateLock.lock()
        guard streamingActive else {
            stateLock.unlock()
            return
        }
        provisionalGeneration &+= 1
        let stagedGen = provisionalGeneration
        pendingProvisionalTrack = trackKind
        pendingProvisionalPhrase = phrase
        pendingProvisionalSegments = segments
        pendingProvisionalTranslatedPhrase = translatedPhrase
        pendingProvisionalTranslatedSegments = translatedSegments
        pendingProvisionalCanContributeToPrompt = canContributeToPrompt
        stateLock.unlock()

 //3. Update HUD interim text and schedule auto-commit dwell timer on main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillStaged = self.streamingActive && self.provisionalGeneration == stagedGen
            self.stateLock.unlock()
            guard stillStaged else { return }

            self.interimPhrase = phrase
            self.translatedInterimPhrase = translatedPhrase ?? ""

            self.provisionalCommitTimer?.invalidate()
            self.provisionalCommitTimer = Timer.scheduledTimer(withTimeInterval: self.provisionalDwellDuration, repeats: false) { [weak self] _ in
                self?.commitPendingProvisionalIfMatching(generation: stagedGen)
            }
        }
    }

    private func commitPendingProvisionalIfMatching(generation: UInt64) {
        stateLock.lock()
        let matches = (provisionalGeneration == generation)
        stateLock.unlock()
        guard matches else { return }
        commitPendingProvisionalSync()
    }

 ///Appends words from an eligible speech phrase to the specified track's rolling prompt FIFO,
 ///clamping to the 20-word context boundary.
    private func appendRollingWordsIfEligible(_ phrase: String, trackKind: AudioTrackKind, canContributeToPrompt: Bool) {
        guard canContributeToPrompt else { return }
        let words = Self.sanitizePromptWords(from: phrase)
        guard !words.isEmpty else { return }
        if trackKind == .primary {
            primaryTrack.rollingWords.append(contentsOf: words)
            if primaryTrack.rollingWords.count > 20 {
                primaryTrack.rollingWords.removeFirst(primaryTrack.rollingWords.count - 20)
            }
        } else {
            secondaryMicTrack.rollingWords.append(contentsOf: words)
            if secondaryMicTrack.rollingWords.count > 20 {
                secondaryMicTrack.rollingWords.removeFirst(secondaryMicTrack.rollingWords.count - 20)
            }
        }
    }

 ///Flushes any pending provisional phrase to disk and the rolling prompt synchronously
 ///(regardless of calling thread), then applies the UI-facing update (`currentTranscript`,
 ///`interimPhrase`, `currentTranslatedTranscript`, `translatedInterimPhrase`, `onPhraseCommitted`,
 ///and invalidating `provisionalCommitTimer`) directly when already on the main thread,
 ///or via `DispatchQueue.main.async` when off-main.
 ///This is the single canonical commit path, used to promote a phrase in
 ///`stageProvisionalPhrase` and its dwell timer, and during `stopStreaming`'s drain.
    internal func commitPendingProvisionalSync() {
        stateLock.lock()
        let phrase = pendingProvisionalPhrase
        let segments = pendingProvisionalSegments
        let translatedPhrase = pendingProvisionalTranslatedPhrase
        let translatedSegments = pendingProvisionalTranslatedSegments
        let trackKind = pendingProvisionalTrack
        let canContribute = pendingProvisionalCanContributeToPrompt
        guard (phrase != nil && !phrase!.isEmpty) || (translatedPhrase != nil && !translatedPhrase!.isEmpty) else {
            stateLock.unlock()
            return
        }
        pendingProvisionalPhrase = nil
        pendingProvisionalSegments = nil
        pendingProvisionalTranslatedPhrase = nil
        pendingProvisionalTranslatedSegments = nil

        var speakerLabel: String? = nil
        let prefixEnd = self.diarizedPrefixEnd
        var attributedSegments: [TranscriptSegment] = []

        if let segs = segments, !segs.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = Self.lastRemoteSpeakerId(in: committedSegments)
                attributed = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: segs,
                    speakerSegments: latestSpeakerSegments,
                    speakerMap: sessionSpeakerMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: fallbackSpeaker,
                    foldedClusters: latestFoldedClusters
                )
            } else {
                attributed = segs
            }
            attributedSegments = attributed
            speakerLabel = attributed.compactMap(\.displaySpeakerLabel).first
            Self.insertSegmentsChronologically(attributed, into: &committedSegments)
        }
        if let tSegs = translatedSegments, !tSegs.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = Self.lastRemoteSpeakerId(in: committedTranslatedSegments)
                attributed = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: tSegs,
                    speakerSegments: latestSpeakerSegments,
                    speakerMap: sessionSpeakerMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: fallbackSpeaker,
                    foldedClusters: latestFoldedClusters
                )
            } else {
                attributed = tSegs
            }
            Self.insertSegmentsChronologically(attributed, into: &committedTranslatedSegments)
        }

        let useFormattedTranscript = isDiarizationActive || dualTrackSessionActive
        let shouldWriteToMarkdown = attributedSegments.isEmpty || attributedSegments.contains(where: TranscriptFormatter.shouldRenderInTranscript)

        if let p = phrase, !p.isEmpty {
            if shouldWriteToMarkdown {
                if trackKind == .primary {
                    primaryTrack.lastCommittedPhrase = p
                } else {
                    secondaryMicTrack.lastCommittedPhrase = p
                }
                appendRollingWordsIfEligible(p, trackKind: trackKind, canContributeToPrompt: canContribute)
            }
            if useFormattedTranscript {
                completedTranscript = TranscriptFormatter.format(segments: committedSegments)
            } else {
                if completedTranscript.isEmpty {
                    completedTranscript = p
                } else {
                    completedTranscript += "\n" + p
                }
            }
        }
        if let tp = translatedPhrase, !tp.isEmpty {
            if shouldWriteToMarkdown {
                if trackKind == .primary {
                    primaryTrack.lastCommittedTranslatedPhrase = tp
                } else {
                    secondaryMicTrack.lastCommittedTranslatedPhrase = tp
                }
            }
            if useFormattedTranscript && activeConfig.translationEnabled {
                completedTranslatedTranscript = TranscriptFormatter.format(segments: committedTranslatedSegments)
            } else {
                if completedTranslatedTranscript.isEmpty {
                    completedTranslatedTranscript = tp
                } else {
                    completedTranslatedTranscript += "\n" + tp
                }
            }
        }
        let writerSource = attributedSegments.first?.source ?? (trackKind == .secondaryMic ? .microphone : (activeAudioSource?.mode ?? .microphone))
        let formattedSnapshot = completedTranscript
        let formattedTranslatedSnapshot = completedTranslatedTranscript
        stateLock.unlock()

        if shouldWriteToMarkdown {
            if let phrase = phrase, !phrase.isEmpty {
                sessionWriter?.appendTranscript(phrase: phrase, timestamp: Date(), source: writerSource, speaker: speakerLabel)
            }
            if let tp = translatedPhrase, !tp.isEmpty {
                sessionWriter?.appendTranslation(phrase: tp, timestamp: Date(), source: writerSource, speaker: speakerLabel)
            }
        }

        let updateUI = { [weak self] in
            guard let self = self else { return }
            self.provisionalCommitTimer?.invalidate()
            self.provisionalCommitTimer = nil
            if self.transparencyAlert != nil {
                self.transparencyAlert = nil
                self.onTransparencyAlert?(nil)
            }
            if let phrase = phrase, !phrase.isEmpty {
                if useFormattedTranscript {
                    self.currentTranscript = formattedSnapshot
                } else {
                    if self.currentTranscript.isEmpty {
                        self.currentTranscript = phrase
                    } else {
                        self.currentTranscript += "\n" + phrase
                    }
                }
                if self.interimPhrase == phrase || self.interimPhrase == phrase + " ···" {
                    self.interimPhrase = ""
                }
                self.onPhraseCommitted?(phrase)
            }

            if let tp = translatedPhrase, !tp.isEmpty {
                if useFormattedTranscript {
                    self.currentTranslatedTranscript = formattedTranslatedSnapshot
                } else {
                    if self.currentTranslatedTranscript.isEmpty {
                        self.currentTranslatedTranscript = tp
                    } else {
                        self.currentTranslatedTranscript += "\n" + tp
                    }
                }
                if self.translatedInterimPhrase == tp || self.translatedInterimPhrase == tp + " ···" {
                    self.translatedInterimPhrase = ""
                }
            }
        }

        if Thread.isMainThread {
            updateUI()
        } else {
            DispatchQueue.main.async {
                updateUI()
            }
        }
    }

    private func commitPhrase(
        _ phrase: String,
        segments: [TranscriptSegment] = [],
        translatedPhrase: String? = nil,
        translatedSegments: [TranscriptSegment]? = nil,
        trackKind: AudioTrackKind = .primary,
        canContributeToPrompt: Bool = false
    ) {
        commitPendingProvisionalSync()

        stateLock.lock()
        var speakerLabel: String? = nil
        let prefixEnd = self.diarizedPrefixEnd
        var attributedSegments: [TranscriptSegment] = []

        if !segments.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = Self.lastRemoteSpeakerId(in: committedSegments)
                attributed = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: segments,
                    speakerSegments: latestSpeakerSegments,
                    speakerMap: sessionSpeakerMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: fallbackSpeaker,
                    foldedClusters: latestFoldedClusters
                )
            } else {
                attributed = segments
            }
            attributedSegments = attributed
            speakerLabel = attributed.compactMap(\.displaySpeakerLabel).first
            Self.insertSegmentsChronologically(attributed, into: &committedSegments)
        }
        if let tSegs = translatedSegments, !tSegs.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = Self.lastRemoteSpeakerId(in: committedTranslatedSegments)
                attributed = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: tSegs,
                    speakerSegments: latestSpeakerSegments,
                    speakerMap: sessionSpeakerMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: fallbackSpeaker,
                    foldedClusters: latestFoldedClusters
                )
            } else {
                attributed = tSegs
            }
            Self.insertSegmentsChronologically(attributed, into: &committedTranslatedSegments)
        }

        let shouldWriteToMarkdown = attributedSegments.isEmpty || attributedSegments.contains(where: TranscriptFormatter.shouldRenderInTranscript)
        if shouldWriteToMarkdown {
            if trackKind == .primary {
                primaryTrack.lastCommittedPhrase = phrase
            } else {
                secondaryMicTrack.lastCommittedPhrase = phrase
            }
            appendRollingWordsIfEligible(phrase, trackKind: trackKind, canContributeToPrompt: canContributeToPrompt)
        }

        let useFormattedTranscript = isDiarizationActive || dualTrackSessionActive
        if useFormattedTranscript {
            completedTranscript = TranscriptFormatter.format(segments: committedSegments)
        } else {
            if completedTranscript.isEmpty {
                completedTranscript = phrase
            } else {
                completedTranscript += "\n" + phrase
            }
        }

        if let tp = translatedPhrase, !tp.isEmpty {
            if shouldWriteToMarkdown {
                if trackKind == .primary {
                    primaryTrack.lastCommittedTranslatedPhrase = tp
                } else {
                    secondaryMicTrack.lastCommittedTranslatedPhrase = tp
                }
            }
            if useFormattedTranscript && activeConfig.translationEnabled {
                completedTranslatedTranscript = TranscriptFormatter.format(segments: committedTranslatedSegments)
            } else {
                if completedTranslatedTranscript.isEmpty {
                    completedTranslatedTranscript = tp
                } else {
                    completedTranslatedTranscript += "\n" + tp
                }
            }
        }
        let writerSource = attributedSegments.first?.source ?? (trackKind == .secondaryMic ? .microphone : (activeAudioSource?.mode ?? .microphone))
        let formattedSnapshot = completedTranscript
        let formattedTranslatedSnapshot = completedTranslatedTranscript
        stateLock.unlock()

 //1. Append to disk via atomic fsync
        if shouldWriteToMarkdown {
            sessionWriter?.appendTranscript(phrase: phrase, timestamp: Date(), source: writerSource, speaker: speakerLabel)
            if let tp = translatedPhrase, !tp.isEmpty {
                sessionWriter?.appendTranslation(phrase: tp, timestamp: Date(), source: writerSource, speaker: speakerLabel)
            }
        }

 //3. Update UI Published values
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.transparencyAlert != nil {
                self.transparencyAlert = nil
                self.onTransparencyAlert?(nil)
            }
            if useFormattedTranscript {
                self.currentTranscript = formattedSnapshot
            } else {
                if self.currentTranscript.isEmpty {
                    self.currentTranscript = phrase
                } else {
                    self.currentTranscript += "\n" + phrase
                }
            }
            self.interimPhrase = ""

            if let tp = translatedPhrase, !tp.isEmpty {
                if useFormattedTranscript {
                    self.currentTranslatedTranscript = formattedTranslatedSnapshot
                } else {
                    if self.currentTranslatedTranscript.isEmpty {
                        self.currentTranslatedTranscript = tp
                    } else {
                        self.currentTranslatedTranscript += "\n" + tp
                    }
                }
            }
            self.translatedInterimPhrase = ""
            self.onPhraseCommitted?(phrase)
        }
    }

 //MARK: - Growing-Prefix Live Diarization Loop (MD2)

    private func diarizationLoopConfig() -> (active: Bool, diarizeActive: Bool, diarizer: (any SpeakerDiarizing)?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (streamingActive, isDiarizationActive, speakerDiarizer)
    }

    private func getLastDiarizationDuration() -> TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastDiarizationDuration
    }

 ///Starts the non-reentrant growing-prefix speaker diarization loop on background Task.
    private func startDiarizationLoop() {
        diarizationTask?.cancel()
        diarizationTask = Task { [weak self] in
 //Wait initial 5.0 seconds before first prefix pass (minimum acoustic duration for clustering)
            try? await Task.sleep(nanoseconds: 5_000_000_000)

            while !Task.isCancelled {
                guard let self = self else { break }
                let (active, diarizeActive, diarizer) = self.diarizationLoopConfig()
                guard active && diarizeActive, let diarizer = diarizer else { break }

                let snapshot = self.snapshotSessionAudioSamples()
                if snapshot.samples.count >= 80_000 { // 5.0s @ 16kHz minimum threshold
                    let startTime = Date()
                    do {
                        let segments = try await diarizer.diarize(samples: snapshot.samples)
                        let duration = Date().timeIntervalSince(startTime)
                        await self.applyDiarizationResults(segments, duration: duration, prefixEnd: snapshot.prefixEnd)
                    } catch {
                        AppLogger.shared.warn("Live growing-prefix diarization pass failed: \(error.localizedDescription)", subsystem: "Diarization")
                    }
                }

                let lastDur = self.getLastDiarizationDuration()
                let stride = max(3.0, 4.0 * lastDur)
                try? await Task.sleep(nanoseconds: UInt64(stride * 1_000_000_000))
            }
        }
    }

 ///Merges newly attributed speaker segments across the growing session prefix under stateLock.
    @discardableResult
    internal func applyDiarizationResultsSync(
        _ segments: [SpeakerSegment],
        duration: TimeInterval,
        prefixEnd: TimeInterval
    ) -> (transcript: String, translated: String)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard streamingActive && isDiarizationActive else { return nil }

        self.lastDiarizationDuration = duration
        let primaryAnchorSec = self.currentPrimaryAnchorSecondsLocked()
        let anchoredSegments: [SpeakerSegment]
        if primaryAnchorSec > 0 {
            anchoredSegments = segments.map {
                SpeakerSegment(
                    speakerId: $0.speakerId,
                    start: $0.start + primaryAnchorSec,
                    end: $0.end + primaryAnchorSec,
                    qualityScore: $0.qualityScore,
                    flags: $0.flags
                )
            }
        } else {
            anchoredSegments = segments
        }
        let anchoredPrefixEnd = prefixEnd + primaryAnchorSec

        self.latestSpeakerSegments = anchoredSegments
        self.diarizedPrefixEnd = anchoredPrefixEnd

 //Match clusters by time overlap with previous labeled intervals
        var foldedClusters = Set<String>()
        let (newMap, newIntervals) = TranscriptFormatter.matchClustersByOverlap(
            speakerSegments: anchoredSegments,
            previousIntervals: self.sessionLabeledIntervals,
            nextAvailableIndex: &self.nextSpeakerIndex,
            foldedClusters: &foldedClusters
        )
        self.sessionSpeakerMap = newMap
        self.sessionLabeledIntervals = newIntervals

 //Runaway warning if minting exceeds normal meeting threshold
        if self.nextSpeakerIndex > 4 {
            AppLogger.shared.warn(
                "Runaway speaker detection warning: nextSpeakerIndex is \(self.nextSpeakerIndex) (> 4). Check audio noise or acoustic cluster fragmentation.",
                subsystem: "Diarization"
            )
        }

 //Store the latest folded clusters for commit paths
        self.latestFoldedClusters = foldedClusters

 //Count qualified (non-folded) speakers present in this pass
        let distinctClusters = Set(anchoredSegments.map(\.speakerId))
        let currentQualifiedSpeakers = distinctClusters.subtracting(foldedClusters).count

 //Single-cluster collapse guard with hysteresis:
 //If current pass has at least as many qualified speakers as the last accepted attribution,
 //it may relabel full committed segments across the entire prefix.
 //If it has fewer, require 3 consecutive lower-count passes before accepting the lower count,
 //preventing a single transient dropout from freezing history permanently.
        let isLower = currentQualifiedSpeakers < self.lastAttributedSpeakerCount
        if isLower {
            self.consecutiveLowerCountPasses += 1
        } else {
            self.consecutiveLowerCountPasses = 0
        }

        let acceptLowerDueToHysteresis = self.consecutiveLowerCountPasses >= 3
        let canRelabelFullPrefix = (currentQualifiedSpeakers >= self.lastAttributedSpeakerCount) || acceptLowerDueToHysteresis

        if canRelabelFullPrefix {
            if currentQualifiedSpeakers > 0 {
                self.lastAttributedSpeakerCount = currentQualifiedSpeakers
                self.lastAttributedPrefixEnd = anchoredPrefixEnd
                self.consecutiveLowerCountPasses = 0
            }
            if !committedSegments.isEmpty {
                self.committedSegments = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: self.committedSegments,
                    speakerSegments: anchoredSegments,
                    speakerMap: newMap,
                    prefixEndTime: anchoredPrefixEnd,
                    foldedClusters: foldedClusters
                )
                self.completedTranscript = TranscriptFormatter.format(segments: self.committedSegments)
            }
            if !committedTranslatedSegments.isEmpty {
                self.committedTranslatedSegments = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: self.committedTranslatedSegments,
                    speakerSegments: anchoredSegments,
                    speakerMap: newMap,
                    prefixEndTime: anchoredPrefixEnd,
                    foldedClusters: foldedClusters
                )
                self.completedTranslatedTranscript = TranscriptFormatter.format(segments: self.committedTranslatedSegments)
            }
        } else {
 //Collapse pass: protect attributed history up to lastAttributedPrefixEnd.
 //Only relabel segments whose start timestamp is at or past lastAttributedPrefixEnd.
            let protectCutoffCenti = Int64(round(self.lastAttributedPrefixEnd * 100))

            if !committedSegments.isEmpty {
                let protected = self.committedSegments.filter { $0.t0 < protectCutoffCenti }
                let trailing = self.committedSegments.filter { $0.t0 >= protectCutoffCenti }
                let mergedTrailing = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: trailing,
                    speakerSegments: anchoredSegments,
                    speakerMap: newMap,
                    prefixEndTime: anchoredPrefixEnd,
                    fallbackSpeaker: Self.lastRemoteSpeakerId(in: protected),
                    foldedClusters: foldedClusters
                )
                self.committedSegments = protected + mergedTrailing
                self.completedTranscript = TranscriptFormatter.format(segments: self.committedSegments)
            }
            if !committedTranslatedSegments.isEmpty {
                let protected = self.committedTranslatedSegments.filter { $0.t0 < protectCutoffCenti }
                let trailing = self.committedTranslatedSegments.filter { $0.t0 >= protectCutoffCenti }
                let mergedTrailing = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: trailing,
                    speakerSegments: anchoredSegments,
                    speakerMap: newMap,
                    prefixEndTime: anchoredPrefixEnd,
                    fallbackSpeaker: Self.lastRemoteSpeakerId(in: protected),
                    foldedClusters: foldedClusters
                )
                self.committedTranslatedSegments = protected + mergedTrailing
                self.completedTranslatedTranscript = TranscriptFormatter.format(segments: self.committedTranslatedSegments)
            }
        }
        return (self.completedTranscript, self.completedTranslatedTranscript)
    }

 ///Dispatches updated transcript from diarization results to MainActor.
    private func applyDiarizationResults(
        _ segments: [SpeakerSegment],
        duration: TimeInterval,
        prefixEnd: TimeInterval
    ) async {
        guard let (updatedTranscript, updatedTranslated) = applyDiarizationResultsSync(
            segments,
            duration: duration,
            prefixEnd: prefixEnd
        ) else { return }

        await MainActor.run { [weak self] in
            guard let self = self, self.isStreaming else { return }
            self.currentTranscript = updatedTranscript
            if self.isTranslationEnabled {
                self.currentTranslatedTranscript = updatedTranslated
            }
        }
    }

 ///Manually triggers a growing-prefix diarization pass for unit tests.
    internal func runDiarizationPassForTesting() async {
        commitPendingProvisionalSync()
        let (active, _, diarizer) = diarizationLoopConfig()
        guard active, let diarizer = diarizer else { return }
        let snapshot = snapshotSessionAudioSamples()
        guard !snapshot.samples.isEmpty else { return }
        let start = Date()
        do {
            let segments = try await diarizer.diarize(samples: snapshot.samples)
            let dur = Date().timeIntervalSince(start)
            await applyDiarizationResults(segments, duration: dur, prefixEnd: snapshot.prefixEnd)
        } catch {
            AppLogger.shared.warn("Testing diarization pass failed: \(error.localizedDescription)", subsystem: "Diarization")
        }
    }

 ///Dynamically toggles or sets speaker diarization mode during or before an active session.
    public func setDiarizationActive(_ enabled: Bool) {
        stateLock.lock()
        let changed = (self.isDiarizationActive != enabled)
        self.isDiarizationActive = enabled
        let active = streamingActive
        stateLock.unlock()

        if changed && active {
            if enabled {
                startDiarizationLoop()
            } else {
                diarizationTask?.cancel()
                diarizationTask = nil
            }
        }
    }

 ///Dynamically toggles or sets live translation state during or before an active session.
    public func setTranslationEnabled(_ enabled: Bool) {
        stateLock.lock()
        activeConfig.translationEnabled = enabled
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.isTranslationEnabled = enabled
        }
    }

 ///Strips any echoed overlap between an incoming transcribed phrase and the previously committed phrase.
 ///
 ///Root cause: `initial_prompt` context feeding back into Whisper can cause the model to repeat the prior phrase
 ///(or its tail) at the start of the next chunk (e.g. "...proceeded to pump air into his stomach. By the time they figured out that"
 ///followed by "And proceeded to pump air into his stomach. By the time they figured out that he was...").
 ///This method identifies the longest common suffix of `prior` matching a prefix of `incoming` (with optional filler words like "and"),
 ///strips the echoed portion, and returns the remaining novel text. If the entire incoming phrase is an echo, returns "".
    internal static func deduplicateOverlap(incoming: String, prior: String) -> String {
        let trimmedIncoming = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrior = prior.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedIncoming.isEmpty else { return "" }
        guard !trimmedPrior.isEmpty else { return trimmedIncoming }

        var incomingWordRanges: [Range<String.Index>] = []
        trimmedIncoming.enumerateSubstrings(in: trimmedIncoming.startIndex..<trimmedIncoming.endIndex, options: .byWords) { _, range, _, _ in
            incomingWordRanges.append(range)
        }

        guard !incomingWordRanges.isEmpty else { return trimmedIncoming }

        var priorWords: [String] = []
        trimmedPrior.enumerateSubstrings(in: trimmedPrior.startIndex..<trimmedPrior.endIndex, options: .byWords) { substr, _, _, _ in
            if let word = substr {
                priorWords.append(word.lowercased())
            }
        }

        guard !priorWords.isEmpty else { return trimmedIncoming }

        let incomingWords = incomingWordRanges.map { String(trimmedIncoming[$0]).lowercased() }

        let fillers: Set<String> = ["and", "so", "but", "or", "then", "because", "also"]
        let startOffsets = (incomingWords.count > 1 && fillers.contains(incomingWords[0])) ? [0, 1] : [0]

        var bestStripCount = 0

        for offset in startOffsets {
            let availableIncoming = Array(incomingWords[offset...])
            guard !availableIncoming.isEmpty else { continue }

 //Check matching against any suffix of priorWords, or full priorWords
            for matchLen in stride(from: min(availableIncoming.count, priorWords.count), through: 1, by: -1) {
                let priorSuffix = Array(priorWords[(priorWords.count - matchLen)...])
                let incomingPrefix = Array(availableIncoming[..<matchLen])

                if priorSuffix == incomingPrefix {
 //Threshold: at least 3 words, OR matched all of priorWords
                    if matchLen >= 3 || matchLen == priorWords.count {
                        let totalStrip = offset + matchLen
                        if totalStrip > bestStripCount {
                            bestStripCount = totalStrip
                        }
                        break
                    }
                }
            }
        }

        guard bestStripCount > 0 else {
            return trimmedIncoming
        }

 //If all words were stripped, the entire chunk was an echo
        if bestStripCount >= incomingWordRanges.count {
            return ""
        }

 //Slice trimmedIncoming from after the bestStripCount-th word
        let lastStrippedRange = incomingWordRanges[bestStripCount - 1]
        let remainderStartIndex = lastStrippedRange.upperBound
        var remainder = String(trimmedIncoming[remainderStartIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)

 //Strip any leading punctuation left behind (e.g. leading comma, period, ellipsis, hyphen)
        while let firstChar = remainder.first, [",", ".", "!", "?", ";", ":", "-", "—", "\"", "'"].contains(firstChar) {
            remainder.removeFirst()
            remainder = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !remainder.isEmpty else { return "" }

 //Capitalize the first letter of the remaining sentence
        let firstLetter = remainder.prefix(1).uppercased()
        return firstLetter + remainder.dropFirst()
    }

 ///Trims leading overlap from transcribed Whisper segments for seamless seam deduplication.
 ///In multi-segment chunks, applies trimming, clamping, and "dedup_trimmed" strictly to the leading overlapping
 ///portion, leaving subsequent segments untouched. Drops segments whose text becomes empty after trimming.
    internal static func trimLeadingOverlapFromSegments(
        segments: [TranscriptSegment],
        rawPhrase: String,
        cleanPhrase: String,
        chunkStartCs: Int64,
        dedupClampCs: Int64,
        source: AudioInputMode? = .microphone
    ) -> [TranscriptSegment] {
        guard !segments.isEmpty else { return [] }
        let isDedupTrimmed = (cleanPhrase != rawPhrase)

        if !isDedupTrimmed {
            return segments.map { seg in
                TranscriptSegment(
                    text: seg.text,
                    t0: chunkStartCs + seg.t0,
                    t1: chunkStartCs + seg.t1,
                    speakerId: seg.speakerId,
                    qualityScore: seg.qualityScore,
                    flags: seg.flags,
                    source: source,
                    noSpeechProb: seg.noSpeechProb
                )
            }
        }

        if segments.count == 1 {
            let seg = segments[0]
            var segFlags = seg.flags
            if !segFlags.contains("dedup_trimmed") {
                segFlags.append("dedup_trimmed")
            }
            let segT0 = max(chunkStartCs + seg.t0, dedupClampCs)
            let segT1 = max(chunkStartCs + seg.t1, segT0)
            return [TranscriptSegment(
                text: cleanPhrase,
                t0: segT0,
                t1: segT1,
                speakerId: seg.speakerId,
                qualityScore: seg.qualityScore,
                flags: segFlags,
                source: source,
                noSpeechProb: seg.noSpeechProb
            )]
        }

        var remainingTrimCount = max(0, rawPhrase.count - cleanPhrase.count)
        var result: [TranscriptSegment] = []

        for seg in segments {
            var segText = seg.text
            var segFlags = seg.flags
            var segT0 = chunkStartCs + seg.t0
            var segT1 = chunkStartCs + seg.t1

            if remainingTrimCount > 0 {
                if !segFlags.contains("dedup_trimmed") {
                    segFlags.append("dedup_trimmed")
                }
                segT0 = max(segT0, dedupClampCs)
                segT1 = max(segT1, segT0)

                if remainingTrimCount >= segText.count {
                    remainingTrimCount -= segText.count
                    segText = ""
                } else {
                    segText = String(segText.dropFirst(remainingTrimCount)).trimmingCharacters(in: .whitespaces)
                    remainingTrimCount = 0
                }
            }

            let trimmed = segText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append(TranscriptSegment(
                    text: segText,
                    t0: segT0,
                    t1: segT1,
                    speakerId: seg.speakerId,
                    qualityScore: seg.qualityScore,
                    flags: segFlags,
                    source: source,
                    noSpeechProb: seg.noSpeechProb
                ))
            }
        }

        return result
    }

 ///True when a phrase has letters but none are lowercase. Whisper copies its prompt's style
 ///(OpenAI prompting guide), so a shouting chunk must never go back in as context (B8).
    internal static func isAllCaps(_ phrase: String) -> Bool {
        phrase.contains(where: \.isLetter) && !phrase.contains(where: \.isLowercase)
    }

 ///plumber: strips ellipses ("...", "…") and drops glyph-less tokens before words enter rollingWords,
 ///preventing Whisper's prompt style-copying from collapsing subsequent chunks into "... ... ...".
    internal static func sanitizePromptWords(from phrase: String) -> [String] {
        guard !phrase.isEmpty, !isAllCaps(phrase) else { return [] }
        return phrase
            .replacingOccurrences(of: "...", with: " ")
            .replacingOccurrences(of: "…", with: " ")
            .split { $0.isWhitespace }
            .map(String.init)
            .filter { !WhisperEngine.isPureMusicOrNonSpeech($0) }
    }

 ///Detects whether an incoming phrase represents a hallucinated repetition loop of recent prompt context (B8).
 ///Returns true only when:
 ///1. The chunk has low acoustic or decoder confidence (low RMS or elevated noSpeechProb), AND
 ///2. The incoming phrase repeats a contiguous run of 4 or more words in order from the rolling prompt.
    internal static func isRepetitionLoop(
        incoming: String,
        rollingWords: [String],
        isLowConfidence: Bool
    ) -> Bool {
        guard isLowConfidence else { return false }
        guard !rollingWords.isEmpty else { return false }
        let trimmed = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var incomingWords: [String] = []
        trimmed.enumerateSubstrings(in: trimmed.startIndex..<trimmed.endIndex, options: .byWords) { substr, _, _, _ in
            if let w = substr { incomingWords.append(w.lowercased()) }
        }
        guard incomingWords.count >= 4 else { return false }

        var rollingWordsList: [String] = []
        for rw in rollingWords {
            rw.enumerateSubstrings(in: rw.startIndex..<rw.endIndex, options: .byWords) { substr, _, _, _ in
                if let w = substr { rollingWordsList.append(w.lowercased()) }
            }
        }
        guard rollingWordsList.count >= 4 else { return false }

        for i in 0...(incomingWords.count - 4) {
            let slice = Array(incomingWords[i..<(i + 4)])
            for j in 0...(rollingWordsList.count - 4) {
                if rollingWordsList[j] == slice[0] &&
                   rollingWordsList[j + 1] == slice[1] &&
                   rollingWordsList[j + 2] == slice[2] &&
                   rollingWordsList[j + 3] == slice[3] {
                    return true
                }
            }
        }

        return false
    }

 ///Formats the rolling initial_prompt passed to Whisper.
 ///Clamped to max 20 words to ensure prompt context preserves cross-chunk continuity.
    internal static func formatInitialPrompt(rollingWords: [String]) -> String? {
        let rolling = rollingWords.suffix(20).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return rolling.isEmpty ? nil : rolling
    }

    internal func buildInitialPrompt(for trackKind: AudioTrackKind = .primary) -> String? {
        let words = (trackKind == .primary) ? primaryTrack.rollingWords : secondaryMicTrack.rollingWords
        return Self.formatInitialPrompt(rollingWords: words)
    }

 //MARK: - Duration Guardrails & Timer

    private func startDurationTimer() {
        sessionTimer?.invalidate()
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleTimerTick()
            }
        }
    }

    private func stopDurationTimer() {
        sessionTimer?.invalidate()
        sessionTimer = nil
    }

    @MainActor
    private func handleTimerTick() {
        guard isStreaming, let start = sessionStartDate else { return }
        let elapsed = Date().timeIntervalSince(start)
        self.elapsedTime = elapsed

 //1. Soft Limit Guardrail: 4 hours (14,400s)
        if elapsed >= 14400.0 && !hasPromptedSoftLimit {
            hasPromptedSoftLimit = true
            let alertMsg = "ℹ️ Continuous live session running for 4 hours. Tap to save if finished."
            self.transparencyAlert = alertMsg
            self.onTransparencyAlert?(alertMsg)
            AppLogger.shared.info(alertMsg, subsystem: "LiveStreaming")
        }

 //2. Hard Stop Guardrail: 5 hours (18,000s)
        if elapsed >= 18000.0 {
            let alertMsg = "🛑 Maximum session duration reached (5 hours). Session auto-saved to disk."
            self.transparencyAlert = alertMsg
            self.onTransparencyAlert?(alertMsg)
            AppLogger.shared.warn(alertMsg, subsystem: "LiveStreaming")

            let result = stopStreaming()
            self.onSessionAutoStopped?(result)
        }
    }

 //MARK: - Temporary Audio Cleanup

 ///Sweeps stale temporary audio files from crashed or unfinalized sessions on startup.
 ///Only deletes files if:
 ///1. The filename contains a PID (`Echo-Temp-<pid>-<sessionId>.wav`) and that process is no longer running (`kill(pid, 0) != 0 && errno == ESRCH`).
 ///2. Or the file is older than `maxAge` (default: 24 hours), preventing deletion of live sessions from concurrent instances (e.g. beta vs release).
    @discardableResult
    public static func sweepStaleTempAudioFiles(maxAge: TimeInterval = 86400) -> Int {
        let tempDir = LiveSessionWriter.tempAudioDirectory
        let fm = FileManager.default
        guard fm.fileExists(atPath: tempDir.path),
              let contents = try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return 0
        }
        var swept = 0
        let now = Date()

        for file in contents {
            let filename = file.lastPathComponent
            guard filename.hasPrefix("Echo-Temp-") && filename.hasSuffix(".wav") else {
                continue
            }

            var isSafeToDelete = false

 //Parse Echo-Temp-<pid>-<sessionId>.wav
            let stripped = filename
                .replacingOccurrences(of: "Echo-Temp-", with: "")
                .replacingOccurrences(of: ".wav", with: "")
            let components = stripped.split(separator: "-")

            if let firstComp = components.first, let pid = Int32(firstComp) {
 //Check if the process is alive
                let killResult = kill(pid, 0)
                if killResult != 0 && errno == ESRCH {
 //Process is confirmed dead. Safe to delete.
                    isSafeToDelete = true
                } else {
 //Process is running (killResult == 0) or owned by another user (EPERM).
 //Do not delete unless older than maxAge.
                    if let attrs = try? fm.attributesOfItem(atPath: file.path),
                       let mtime = attrs[.modificationDate] as? Date,
                       now.timeIntervalSince(mtime) > maxAge {
                        isSafeToDelete = true
                    }
                }
            } else {
 //Legacy format (no PID): only delete if older than maxAge
                if let attrs = try? fm.attributesOfItem(atPath: file.path),
                   let mtime = attrs[.modificationDate] as? Date,
                   now.timeIntervalSince(mtime) > maxAge {
                    isSafeToDelete = true
                }
            }

            if isSafeToDelete {
                do {
                    try fm.removeItem(at: file)
                    swept += 1
                } catch {
                    AppLogger.shared.error("Failed to delete stale temp audio at \(file.path): \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
                }
            }
        }
        if swept > 0 {
            AppLogger.shared.info("Swept \(swept) stale temporary audio file(s) from previous sessions.", subsystem: "LiveStreaming")
        }
        return swept
    }
}
