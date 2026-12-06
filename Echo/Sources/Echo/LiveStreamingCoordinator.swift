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
    private var value: Result<T, Error>?

    func set(_ result: Result<T, Error>) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func get() -> Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return value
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

 //MARK: - Internal Dependencies
    private let ringBuffer: AudioRingBuffer
    private var sessionWriter: LiveSessionWriter?
    private var rollingWords: [String] = []
    private var completedTranscript: String = ""
    private var completedTranslatedTranscript: String = ""
    private var lastCommittedPhrase: String = ""
    private var lastCommittedTranslatedPhrase: String = ""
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
    private var activeConfig: AppConfig = AppConfig.default

    public init(ringBufferConfig: AudioRingBuffer.Configuration = .standard) {
        self.ringBuffer = AudioRingBuffer(config: ringBufferConfig)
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

        let effectiveDiarization = isDiarizationActive ?? self.isDiarizationActive
        self.activeWhisperEngine = engine
        self.activeAudioSource = audioSource
        self.activeConfig = config
        self.isDiarizationActive = effectiveDiarization
        if let d = diarizer {
            self.speakerDiarizer = d
        } else if self.speakerDiarizer == nil {
            self.speakerDiarizer = SpeakerDiarizer()
        }
        self.latestSpeakerSegments = []
        self.lastDiarizationDuration = 0.0
        self.rollingWords.removeAll()
        self.pendingProvisionalCanContributeToPrompt = false
        self.completedTranscript = ""
        self.completedTranslatedTranscript = ""
        self.lastCommittedPhrase = ""
        self.lastCommittedTranslatedPhrase = ""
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
            stateLock.unlock()
            completion(.failure(error))
            return
        }
        self.sessionWriter = writer
        let mdURL = writer.markdownFileURL
        let trURL = writer.translationMarkdownFileURL
        let audioURL = writer.audioArchiveURL

 //2. Reset Ring Buffer, Session Audio Buffer, and State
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
        ringBuffer.reset(resetCounter: true)
        if config.soundCuesEnabled {
            ringBuffer.armStartCueGuard()
        }
        lastCommittedPhrase = ""
        lastCommittedTranslatedPhrase = ""
        pendingProvisionalPhrase = nil
        pendingProvisionalTranslatedPhrase = nil
        pendingProvisionalSegments = nil
        pendingProvisionalTranslatedSegments = nil
        committedSegments = []
        committedTranslatedSegments = []
        rollingWords.removeAll()
        pendingProvisionalCanContributeToPrompt = false
        completedTranscript = ""
        completedTranslatedTranscript = ""

        stateLock.unlock()

 //3. Connect Audio Capture Tap and Error Handler
        audioSource.onSamplesCaptured = { [weak self] samples in
            self?.handleIncomingSamples(samples)
        }
        audioSource.onError = { [weak self] error in
            self?.handleAudioSourceError(error)
        }
        audioSource.onWaitingForAudio = { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.onWaitingForAudio?()
            }
        }

 //4. Start Hardware Streaming Capture (async - see this method's doc comment)
        audioSource.startStreaming { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
 //Roll back the state optimistically set above so a failed start leaves
 //the coordinator exactly as if startStreaming had never been called.
                self.stateLock.lock()
                self.streamingActive = false
                self.sessionWriter = nil
                self.activeAudioSource = nil
                self.activeWhisperEngine = nil
                self.sessionStartDate = nil
                self.diarizationTask?.cancel()
                self.diarizationTask = nil
                self.stateLock.unlock()
                audioSource.onSamplesCaptured = nil
                audioSource.onError = nil
                audioSource.onWaitingForAudio = nil
                AppLogger.shared.error("Failed to start audio source for live streaming: \(error.localizedDescription)", subsystem: "LiveStreaming")
                completion(.failure(error))

            case .success:
                if effectiveDiarization {
                    self.startDiarizationLoop()
                }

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

                AppLogger.shared.info("Live streaming session started [Session ID: \(writer.sessionId), Audio Archive: \(writer.audioArchiveURL != nil ? "wav" : "disabled"), Translation: \(config.translationEnabled), Diarization: \(self.isDiarizationActive)]", subsystem: "LiveStreaming")
                completion(.success((writer.sessionId, writer.sessionStartDate)))
            }
        }
    }

 ///Convenience overload supporting existing callers and unit tests passing AudioCapture
 ///directly. Stays synchronous/`throws`: AudioCapture's startStreaming(completion:) always
 ///fires its completion before returning (mic start via AVAudioEngine is fast), so the
 ///full chain above resolves synchronously for this overload and blocking here is safe -
 ///unlike the async process-tap path, which is why the primary overload above is
 ///completion-based instead.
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
        switch box.get() {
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

 ///Dynamically switches the active audio input source (e.g. Microphone <-> System Audio)
 ///during live streaming. Non-blocking: reports success/failure via `completion`, which
 ///may fire on any thread/queue.
 ///
 ///this used to `try newSource.startStreaming` synchronously,
 ///which could block for up to 5s when switching to System Audio. See
 ///AudioInputSource.startStreaming's doc comment.
    public func switchAudioInputSource(
        to newSource: any AudioInputSource,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void = { _ in }
    ) {
        stateLock.lock()
        guard streamingActive else {
            stateLock.unlock()
            completion(.success(()))
            return
        }
        let oldSource = activeAudioSource
        stateLock.unlock()

 //Configure new source tap before starting
        newSource.onSamplesCaptured = { [weak self] samples in
            self?.handleIncomingSamples(samples)
        }
        newSource.onError = { [weak self] error in
            self?.handleAudioSourceError(error)
        }
        newSource.onWaitingForAudio = { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.onWaitingForAudio?()
            }
        }

 //Start new source first to guarantee it is operational before stopping old source
        newSource.startStreaming { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                newSource.onSamplesCaptured = nil
                newSource.onError = nil
                newSource.onWaitingForAudio = nil
                AppLogger.shared.error("Failed to start new audio source \(type(of: newSource)): \(error.localizedDescription)", subsystem: "LiveStreaming")
                completion(.failure(error))

            case .success:
 //Atomically switch activeAudioSource and stop old source
                self.stateLock.lock()
                guard self.streamingActive else {
 //Streaming stopped while newSource was starting
                    self.stateLock.unlock()
                    newSource.onSamplesCaptured = nil
                    newSource.onError = nil
                    newSource.onWaitingForAudio = nil
                    newSource.stopStreaming()
                    completion(.success(()))
                    return
                }
                self.activeAudioSource = newSource
                self.stateLock.unlock()

                oldSource?.onSamplesCaptured = nil
                oldSource?.onError = nil
                oldSource?.onWaitingForAudio = nil
                oldSource?.stopStreaming()
                AppLogger.shared.info("Switched live streaming audio input source to \(type(of: newSource))", subsystem: "LiveStreaming")
                completion(.success(()))
            }
        }
    }

    private func handleAudioSourceError(_ error: Error) {
        AppLogger.shared.error("Active audio source reported fatal error: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
        _ = stopStreaming()
        onStreamingError?(error)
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
        engine: any WhisperTranscribing,
        config: AppConfig = .default
    ) {
        stateLock.lock()
        activeWhisperEngine = engine
        activeConfig = config
        streamingActive = true
        sessionGeneration += 1
        isStreaming = true
        let int16s = samples.map { sample in
            Int16(max(-32768.0, min(32767.0, round(sample * 32767.0))))
        }
        if sessionAudioBuffer.count + int16s.count <= sessionAudioBufferCap {
            sessionAudioBuffer.append(contentsOf: int16s)
        }
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.isTranslationEnabled = config.translationEnabled
        }
        dispatchChunkToWhisper(AudioRingBuffer.Chunk(samples: samples, startSample: startSample))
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
        let liveTask = diarizationTask
        diarizationTask?.cancel()
        diarizationTask = nil

 //1. Stop audio capture immediately so no further buffers arrive
        let source = activeAudioSource
        source?.onSamplesCaptured = nil
        source?.onError = nil
        source?.stopStreaming()

 //2. Stop timers
        stopDurationTimer()
        DispatchQueue.main.async { [weak self] in
            self?.provisionalCommitTimer?.invalidate()
            self?.provisionalCommitTimer = nil
        }

 //3. Flush any pending speech in the ring buffer
        let trailingChunk = ringBuffer.flushChunk()

        let engine = self.activeWhisperEngine
        let prompt = self.buildInitialPrompt()
        let language = self.activeConfig.language
        let stopGeneration = self.sessionGeneration

 //Release stateLock BEFORE draining processingQueue to prevent deadlock with in-flight chunks
        stateLock.unlock()

        if let completion = completion {
            processingQueue.async { [weak self] in
                guard let self = self else { return }
                Task {
                    let result = await self.finalizeStop(
                        trailingChunk: trailingChunk,
                        engine: engine,
                        prompt: prompt,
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
                    trailingChunk: trailingChunk,
                    engine: engine,
                    prompt: prompt,
                    language: language,
                    stopGeneration: stopGeneration
                )
            }
            return result
        }
    }

    private func finalizeStopSync(
        trailingChunk: AudioRingBuffer.Chunk?,
        engine: (any WhisperTranscribing)?,
        prompt: String?,
        language: String,
        stopGeneration: Int
    ) -> LiveSessionResult {
        processTrailingChunkSync(
            trailingChunk: trailingChunk,
            engine: engine,
            prompt: prompt,
            language: language,
            stopGeneration: stopGeneration
        )

        stateLock.lock()
        let diarizeActive = self.isDiarizationActive
        let int16s = self.sessionAudioBuffer
        let rawCommitted = self.committedSegments
        let rawTranslated = self.committedTranslatedSegments
        let writer = self.sessionWriter
        let trURL = writer?.translationMarkdownFileURL
        let fallbackDuration = sessionStartDate.map { Date().timeIntervalSince($0) } ?? elapsedTime
        stateLock.unlock()

        let audioDuration: Double = !int16s.isEmpty ? (Double(int16s.count) / 16000.0) : fallbackDuration
        let writerResult = writer?.finishSession(duration: audioDuration)

 //: Write sidecar unconditionally for every Meeting Mode session
        var sidecarURL: URL? = nil
        do {
            sidecarURL = try writer?.writeSidecar(
                segments: rawCommitted,
                duration: audioDuration,
                labelsFinal: !diarizeActive,
                stage2Status: diarizeActive ? "pending" : "skipped"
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
            finalSegments: rawCommitted,
            finalTranslatedSegments: rawTranslated,
            duration: audioDuration
        )
    }

    private func stopStateSnapshot() -> (
        diarizeActive: Bool,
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
        trailingChunk: AudioRingBuffer.Chunk?,
        engine: (any WhisperTranscribing)?,
        prompt: String?,
        language: String,
        stopGeneration: Int,
        liveDiarizationTask: Task<Void, Never>?
    ) async -> LiveSessionResult {
        processTrailingChunkSync(
            trailingChunk: trailingChunk,
            engine: engine,
            prompt: prompt,
            language: language,
            stopGeneration: stopGeneration
        )

 //Await in-flight live prefix diarization pass before Stage 2 starts
        _ = await liveDiarizationTask?.result

        let snapshot = stopStateSnapshot()
        let audioDuration: Double = !snapshot.int16s.isEmpty ? (Double(snapshot.int16s.count) / 16000.0) : snapshot.fallbackDuration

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

        if snapshot.diarizeActive, let diarizer = snapshot.diarizer, !snapshot.int16s.isEmpty {
            let floatSamples = snapshot.int16s.map { Float($0) / 32767.0 }
            do {
                let stage2SpeakerSegments = try await diarizer.diarize(samples: floatSamples)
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
                    var clusterDurations: [String: Double] = [:]
                    for seg in stage2SpeakerSegments {
                        let dur = max(0.0, seg.end - seg.start)
                        clusterDurations[seg.speakerId, default: 0.0] += dur
                    }
                    let distinctSpeakers = Set(finalSegments.compactMap(\.speakerId))
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: true,
                        stage2Status: "ok",
                        speakerCount: distinctSpeakers.count,
                        stage2ClusterDurations: clusterDurations
                    )
                    let durStr = clusterDurations.map { "\($0.key): \(String(format: "%.1f", $0.value))s" }.sorted().joined(separator: ", ")
                    AppLogger.shared.info("Stage 2 completed: \(distinctSpeakers.count) speaker(s) (\(durStr))", subsystem: "Diarization")
                } else {
 //Stage 2 returned empty: mark existing sidecar as labelsFinal: false with stage2Status: "empty"
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: false,
                        stage2Status: "empty",
                        speakerCount: Set(finalSegments.compactMap(\.speakerId)).count
                    )
                }
            } catch {
                AppLogger.shared.error("Stage 2 full-session diarization relabel pass failed: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
                do {
                    sidecarURL = try snapshot.writer?.writeSidecar(
                        segments: finalSegments,
                        duration: audioDuration,
                        labelsFinal: false,
                        stage2Status: "failed"
                    )
                } catch {
                    AppLogger.shared.error("Failed to write fallback final sidecar: \(error.localizedDescription)", subsystem: "LiveStreaming", error: error)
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

    private func processTrailingChunkSync(
        trailingChunk: AudioRingBuffer.Chunk?,
        engine: (any WhisperTranscribing)?,
        prompt: String?,
        language: String,
        stopGeneration: Int
    ) {
        commitPendingProvisionalSync()

        guard let trailingChunk = trailingChunk, trailingChunk.samples.count >= 4800, let engine = engine else {
            return
        }

        let trailing = trailingChunk.samples
        let trailingStart = trailingChunk.startSample
        let chunkStartSec = Double(trailingStart) / 16000.0
        let chunkStartCs = Int64(round(chunkStartSec * 100.0))
        let chunkDurationSec = Double(trailing.count) / 16000.0
        let overlapSec = min(ringBuffer.config.overlapDuration, chunkDurationSec)
        let dedupClampSec = chunkStartSec + overlapSec
        let dedupClampCs = Int64(round(dedupClampSec * 100.0))

        let trailingRms = AudioMetering.calculate(trailing).rms
        guard trailingRms >= 0.002 else {
            AppLogger.shared.debug("Skipping trailing audio buffer below acoustic threshold (rms: \(String(format: "%.5f", trailingRms))).", subsystem: "LiveStreaming")
            return
        }

        do {
            if activeConfig.translationEnabled {
                let (orig, trans, detected) = try engine.transcribeDualPass(
                    samples: trailing,
                    initialPrompt: prompt,
                    language: language
                )
                if let d = detected {
                    DispatchQueue.main.async { self.detectedLanguage = d }
                }
                if !orig.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(orig) && !WhisperEngine.isStandaloneOutroPhrase(orig) {
                    stateLock.lock()
                    let stillCurrent = (self.sessionGeneration == stopGeneration)
                    let priorForTrailing = self.pendingProvisionalPhrase ?? self.lastCommittedPhrase
                    stateLock.unlock()
                    if stillCurrent {
                        let cleanTrailing = LiveStreamingCoordinator.deduplicateOverlap(incoming: orig, prior: priorForTrailing)
                        if !cleanTrailing.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanTrailing) && !WhisperEngine.isStandaloneOutroPhrase(cleanTrailing) {
                            let isDedupTrimmed = (cleanTrailing != orig)
                            var segFlags: [String] = []
                            var segT0 = chunkStartCs
                            var segT1 = chunkStartCs + Int64(round(chunkDurationSec * 100.0))
                            if isDedupTrimmed {
                                segFlags.append("dedup_trimmed")
                                segT0 = max(segT0, dedupClampCs)
                                segT1 = max(segT1, segT0)
                            }
                            let currentSourceMode = self.activeAudioSource?.mode ?? .microphone
                            let sessionSegs = [TranscriptSegment(
                                text: cleanTrailing,
                                t0: segT0,
                                t1: segT1,
                                speakerId: nil,
                                qualityScore: nil,
                                flags: segFlags,
                                source: currentSourceMode
                            )]
                            var transSegs: [TranscriptSegment]? = nil
                            if !trans.isEmpty {
                                transSegs = [TranscriptSegment(
                                    text: trans,
                                    t0: segT0,
                                    t1: segT1,
                                    speakerId: nil,
                                    qualityScore: nil,
                                    flags: [],
                                    source: currentSourceMode
                                )]
                            }
                            let trailingRms = AudioMetering.calculate(trailing).rms
                            let canContributeTrailing = (trailingRms >= 0.002)
                            commitPhrase(cleanTrailing, segments: sessionSegs, translatedPhrase: trans.isEmpty ? nil : trans, translatedSegments: transSegs, canContributeToPrompt: canContributeTrailing)
                        }
                    }
                }
            } else {
                let segments = try engine.transcribeSegments(
                    samples: trailing,
                    initialPrompt: prompt,
                    language: language
                )
                let phrase = segments.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !phrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(phrase) && !WhisperEngine.isStandaloneOutroPhrase(phrase) {
                    stateLock.lock()
                    let stillCurrent = (self.sessionGeneration == stopGeneration)
                    let priorForTrailing = self.pendingProvisionalPhrase ?? self.lastCommittedPhrase
                    let currentSourceMode = self.activeAudioSource?.mode ?? .microphone
                    stateLock.unlock()
                    if stillCurrent {
                        let cleanTrailing = LiveStreamingCoordinator.deduplicateOverlap(incoming: phrase, prior: priorForTrailing)
                        if !cleanTrailing.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanTrailing) && !WhisperEngine.isStandaloneOutroPhrase(cleanTrailing) {
                            let sessionSegments = LiveStreamingCoordinator.trimLeadingOverlapFromSegments(
                                segments: segments,
                                rawPhrase: phrase,
                                cleanPhrase: cleanTrailing,
                                chunkStartCs: chunkStartCs,
                                dedupClampCs: dedupClampCs,
                                source: currentSourceMode
                            )
                            let trailingRms = AudioMetering.calculate(trailing).rms
                            let avgNoSpeech: Float
                            let probs = segments.compactMap { $0.noSpeechProb }
                            if !probs.isEmpty {
                                avgNoSpeech = probs.reduce(0, +) / Float(probs.count)
                            } else {
                                avgNoSpeech = 0.0
                            }
                            let canContributeTrailing = (trailingRms >= 0.002 && avgNoSpeech < 0.40)
                            commitPhrase(cleanTrailing, segments: sessionSegments, canContributeToPrompt: canContributeTrailing)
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
        self.ringBuffer.reset(resetCounter: true)
        self.activeWhisperEngine = nil
        self.activeAudioSource = nil
        self.lastCommittedPhrase = ""
        self.lastCommittedTranslatedPhrase = ""
        self.pendingProvisionalPhrase = nil
        self.pendingProvisionalTranslatedPhrase = nil
        self.pendingProvisionalSegments = nil
        self.pendingProvisionalTranslatedSegments = nil
        self.committedSegments = []
        self.committedTranslatedSegments = []
        self.rollingWords.removeAll()
        self.completedTranscript = ""
        self.completedTranslatedTranscript = ""

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isStreaming = false
            self.chunkState = .idle
            self.interimPhrase = ""
            self.translatedInterimPhrase = ""
            self.sessionTranslationMarkdownURL = nil
        }

        AppLogger.shared.info("Live streaming session ended [Duration: \(String(format: "%.1f", duration))s, Words: \(totalWords)]", subsystem: "LiveStreaming")
        return result
    }

 ///Discards the current streaming session without saving or finalizing.
 ///Immediately halts capture, purges the ring buffer, and deletes partial session files from disk.
    public func discardStreaming() {
        stateLock.lock()
        defer { stateLock.unlock() }

        guard streamingActive else {
            AppLogger.shared.debug("discardStreaming() called while not actively streaming; ignoring.", subsystem: "LiveStreaming")
            return
        }
        streamingActive = false
        sessionGeneration += 1

 //1. Stop audio capture immediately
        let source = activeAudioSource
        source?.onSamplesCaptured = nil
        source?.stopStreaming()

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
        lastCommittedPhrase = ""
        lastCommittedTranslatedPhrase = ""
        pendingProvisionalPhrase = nil
        pendingProvisionalTranslatedPhrase = nil
        pendingProvisionalSegments = nil
        pendingProvisionalTranslatedSegments = nil
        committedSegments = []
        committedTranslatedSegments = []
        rollingWords.removeAll()
        pendingProvisionalCanContributeToPrompt = false

 //4. Purge ring buffer and active engine references
        sessionAudioBuffer.removeAll(keepingCapacity: false)
        isSessionAudioCapExceeded = false
        hasFired350Warning = false
        sessionSpeakerMap.removeAll()
        sessionLabeledIntervals.removeAll()
        nextSpeakerIndex = 0
        diarizedPrefixEnd = 0.0
        ringBuffer.reset(resetCounter: true)
        activeWhisperEngine = nil
        activeAudioSource = nil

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
        }

        AppLogger.shared.info("Live streaming session discarded by user (Cancel) — all in-progress files deleted.", subsystem: "LiveStreaming")
    }

 //MARK: - Audio Processing Pipeline

    private func handleIncomingSamples(_ samples: [Float]) {
        if !samples.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.onAudioReceived?()
            }
        }

        let int16s = samples.map { sample in
            Int16(max(-32768.0, min(32767.0, round(sample * 32767.0))))
        }

        stateLock.lock()
        let active = streamingActive
        let writer = sessionWriter
        if active {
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
        }
        stateLock.unlock()

        guard active else { return }

 //Write raw audio samples to archive sink if enabled
        writer?.appendAudioSamples(samples)

 //Append to ring buffer and detect dynamic pauses
        if let chunk = ringBuffer.appendChunk(samples: samples) {
            dispatchChunkToWhisper(chunk)
        }
    }

    private func dispatchChunkToWhisper(_ chunk: AudioRingBuffer.Chunk) {
        let chunkSamples = chunk.samples
        let chunkStartSample = chunk.startSample
        let chunkRMS = AudioMetering.calculate(chunkSamples).rms
        guard chunkRMS >= 0.002 else {
            AppLogger.shared.debug("Dropping non-speech audio chunk with sub-floor energy (rms: \(String(format: "%.5f", chunkRMS))).", subsystem: "LiveStreaming")
            return
        }

        let chunkStartSec = Double(chunkStartSample) / 16000.0
        let chunkStartCs = Int64(round(chunkStartSec * 100.0))
        let chunkDurationSec = Double(chunkSamples.count) / 16000.0
        let overlapSec = min(ringBuffer.config.overlapDuration, chunkDurationSec)
        let dedupClampSec = chunkStartSec + overlapSec
        let dedupClampCs = Int64(round(dedupClampSec * 100.0))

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
        let prompt = buildInitialPrompt()
        let language = activeConfig.language
        let translationEnabled = activeConfig.translationEnabled
        stateLock.unlock()

        guard active, let engine = engine else { return }

        processingQueue.async { [weak self] in
            guard let self = self else { return }

            do {
                if translationEnabled {
 //& 6.1.4: Shared-encoder dual-pass decode (Pass 1: transcribe, Pass 2: translate to English)
                    let (rawPhrase, rawTranslated, detectedLang) = try engine.transcribeDualPass(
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
                        let stillCurrentGeneration = (self.sessionGeneration == dispatchedGeneration)
                        let prior = self.pendingProvisionalPhrase ?? self.lastCommittedPhrase
                        let currentSourceMode = self.activeAudioSource?.mode ?? .microphone
                        let currentRolling = self.rollingWords
                        self.stateLock.unlock()

                        if stillCurrentGeneration {
                            let cleanPhrase = LiveStreamingCoordinator.deduplicateOverlap(incoming: rawPhrase, prior: prior)
                            let isLowConfidence = (chunkRms < 0.002)
                            let isLoop = LiveStreamingCoordinator.isRepetitionLoop(
                                incoming: cleanPhrase,
                                rollingWords: currentRolling,
                                isLowConfidence: isLowConfidence
                            )

                            if isLoop {
                                AppLogger.shared.warn("Meeting Mode repetition loop detected; dropping repeating chunk '\(cleanPhrase)' and clearing rolling prompt", subsystem: "LiveStreaming")
                                self.stateLock.lock()
                                self.rollingWords.removeAll()
                                self.stateLock.unlock()
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else { return }
                                    self.interimPhrase = ""
                                    self.translatedInterimPhrase = ""
                                }
                            } else if !cleanPhrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanPhrase) {
                                let isDedupTrimmed = (cleanPhrase != rawPhrase)
                                var segFlags: [String] = []
                                var segT0 = chunkStartCs
                                var segT1 = chunkStartCs + Int64(round(chunkDurationSec * 100.0))
                                if isDedupTrimmed {
                                    segFlags.append("dedup_trimmed")
                                    segT0 = max(segT0, dedupClampCs)
                                    segT1 = max(segT1, segT0)
                                }
                                let sessionSegs = [TranscriptSegment(
                                    text: cleanPhrase,
                                    t0: segT0,
                                    t1: segT1,
                                    speakerId: nil,
                                    qualityScore: nil,
                                    flags: segFlags,
                                    source: currentSourceMode
                                )]
                                var transSegs: [TranscriptSegment]? = nil
                                if !rawTranslated.isEmpty {
                                    transSegs = [TranscriptSegment(
                                        text: rawTranslated,
                                        t0: segT0,
                                        t1: segT1,
                                        speakerId: nil,
                                        qualityScore: nil,
                                        flags: [],
                                        source: currentSourceMode
                                    )]
                                }
                                let canContribute = (chunkRms >= 0.002)
                                self.stageProvisionalPhrase(
                                    cleanPhrase,
                                    segments: sessionSegs,
                                    translatedPhrase: rawTranslated.isEmpty ? nil : rawTranslated,
                                    translatedSegments: transSegs,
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
                        let stillCurrentGeneration = (self.sessionGeneration == dispatchedGeneration)
                        let prior = self.pendingProvisionalPhrase ?? self.lastCommittedPhrase
                        let currentSourceMode = self.activeAudioSource?.mode ?? .microphone
                        let currentRolling = self.rollingWords
                        self.stateLock.unlock()

                        if stillCurrentGeneration {
 //De-duplicate incoming text against the provisional / last committed phrase:
 //strips echoed initial_prompt repetition before text reaches UI or disk.
                            let cleanPhrase = LiveStreamingCoordinator.deduplicateOverlap(incoming: rawPhrase, prior: prior)
                            let avgNoSpeechProb: Float
                            let probs = segments.compactMap { $0.noSpeechProb }
                            avgNoSpeechProb = probs.isEmpty ? 0.0 : probs.reduce(0, +) / Float(probs.count)
                            let isLowConfidence = (chunkRms < 0.002 || avgNoSpeechProb >= 0.40)
                            let isLoop = LiveStreamingCoordinator.isRepetitionLoop(
                                incoming: cleanPhrase,
                                rollingWords: currentRolling,
                                isLowConfidence: isLowConfidence
                            )

                            if isLoop {
                                AppLogger.shared.warn("Meeting Mode repetition loop detected; dropping repeating chunk '\(cleanPhrase)' and clearing rolling prompt", subsystem: "LiveStreaming")
                                self.stateLock.lock()
                                self.rollingWords.removeAll()
                                self.stateLock.unlock()
                                DispatchQueue.main.async { [weak self] in
                                    guard let self = self else { return }
                                    self.interimPhrase = ""
                                }
                            } else if !cleanPhrase.isEmpty && !WhisperEngine.isPureMusicOrNonSpeech(cleanPhrase) {
                                let sessionSegments = LiveStreamingCoordinator.trimLeadingOverlapFromSegments(
                                    segments: segments,
                                    rawPhrase: rawPhrase,
                                    cleanPhrase: cleanPhrase,
                                    chunkStartCs: chunkStartCs,
                                    dedupClampCs: dedupClampCs,
                                    source: currentSourceMode
                                )
                                let canContribute = !isLowConfidence
                                self.stageProvisionalPhrase(cleanPhrase, segments: sessionSegments, canContributeToPrompt: canContribute)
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
        canContributeToPrompt: Bool = true
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isStreaming else { return }

 //1. Promote previous provisional phrase to official transcript
            self.commitPendingProvisionalSync()

 //2. Stage new phrase as provisional
            self.stateLock.lock()
            self.pendingProvisionalPhrase = phrase
            self.pendingProvisionalSegments = segments
            self.pendingProvisionalTranslatedPhrase = translatedPhrase
            self.pendingProvisionalTranslatedSegments = translatedSegments
            self.pendingProvisionalCanContributeToPrompt = canContributeToPrompt
            self.stateLock.unlock()

            self.interimPhrase = phrase
 //, 2026-09-13: this used to only assign translatedInterimPhrase when
 //translatedPhrase was non-nil, leaving the "···" in-progress marker (set by
 //dispatchChunkToWhisper while Pass 2 was still running) stuck on screen
 //whenever a chunk's translation came back empty - unlike interimPhrase above,
 //which is always overwritten. Always set it, clearing to "" when there's
 //nothing to show, same as the original-language pane.
            self.translatedInterimPhrase = translatedPhrase ?? ""

 //3. Schedule auto-commit timer: promote to official transcript after dwell duration if no speech follows
            self.provisionalCommitTimer?.invalidate()
            self.provisionalCommitTimer = Timer.scheduledTimer(withTimeInterval: self.provisionalDwellDuration, repeats: false) { [weak self] _ in
                self?.commitPendingProvisionalSync()
            }
        }
    }


 ///Appends words from an eligible speech phrase to the rolling prompt FIFO,
 ///clamping to the 20-word context boundary.
    private func appendRollingWordsIfEligible(_ phrase: String, canContributeToPrompt: Bool) {
        guard canContributeToPrompt else { return }
        let words = Self.sanitizePromptWords(from: phrase)
        guard !words.isEmpty else { return }
        rollingWords.append(contentsOf: words)
        if rollingWords.count > 20 {
            rollingWords.removeFirst(rollingWords.count - 20)
        }
    }

 ///Flushes any pending provisional phrase to disk and the rolling prompt synchronously
 ///(regardless of calling thread), then applies the UI-facing update (`currentTranscript`,
 ///`interimPhrase`, `currentTranslatedTranscript`, `translatedInterimPhrase`, `onPhraseCommitted`,
 ///and invalidating `provisionalCommitTimer`) directly when already on the main thread,
 ///or via `DispatchQueue.main.async` when off-main.
 ///This is the single canonical commit path, used to promote a phrase in
 ///`stageProvisionalPhrase` and its dwell timer (both on-main), and during
 ///`stopStreaming`'s `processingQueue.sync` drain (off-main).
    internal func commitPendingProvisionalSync() {
        stateLock.lock()
        let phrase = pendingProvisionalPhrase
        let segments = pendingProvisionalSegments
        let translatedPhrase = pendingProvisionalTranslatedPhrase
        let translatedSegments = pendingProvisionalTranslatedSegments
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

        if let segs = segments, !segs.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = committedSegments.last?.speakerId
                attributed = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: segs,
                    speakerSegments: latestSpeakerSegments,
                    speakerMap: sessionSpeakerMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: fallbackSpeaker,
                    foldedClusters: latestFoldedClusters
                )
                speakerLabel = attributed.compactMap(\.displaySpeakerLabel).first
            } else {
                attributed = segs
            }
            committedSegments.append(contentsOf: attributed)
        }
        if let tSegs = translatedSegments, !tSegs.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = committedTranslatedSegments.last?.speakerId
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
            committedTranslatedSegments.append(contentsOf: attributed)
        }

        if let p = phrase, !p.isEmpty {
            lastCommittedPhrase = p
            appendRollingWordsIfEligible(p, canContributeToPrompt: pendingProvisionalCanContributeToPrompt)
            if isDiarizationActive {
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
            lastCommittedTranslatedPhrase = tp
            if isDiarizationActive && activeConfig.translationEnabled {
                completedTranslatedTranscript = TranscriptFormatter.format(segments: committedTranslatedSegments)
            } else {
                if completedTranslatedTranscript.isEmpty {
                    completedTranslatedTranscript = tp
                } else {
                    completedTranslatedTranscript += "\n" + tp
                }
            }
        }
        let currentMode = activeAudioSource?.mode ?? .microphone
        stateLock.unlock()

        if let phrase = phrase, !phrase.isEmpty {
            sessionWriter?.appendTranscript(phrase: phrase, timestamp: Date(), source: currentMode, speaker: speakerLabel)
        }

        if let tp = translatedPhrase, !tp.isEmpty {
            sessionWriter?.appendTranslation(phrase: tp, timestamp: Date(), source: currentMode, speaker: speakerLabel)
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
                if self.isDiarizationActive {
                    self.currentTranscript = self.completedTranscript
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
                if self.isDiarizationActive {
                    self.currentTranslatedTranscript = self.completedTranslatedTranscript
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
        canContributeToPrompt: Bool = false
    ) {
        commitPendingProvisionalSync()

        stateLock.lock()
        var speakerLabel: String? = nil
        let prefixEnd = self.diarizedPrefixEnd

        lastCommittedPhrase = phrase
        if !segments.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = committedSegments.last?.speakerId
                attributed = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: segments,
                    speakerSegments: latestSpeakerSegments,
                    speakerMap: sessionSpeakerMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: fallbackSpeaker,
                    foldedClusters: latestFoldedClusters
                )
                speakerLabel = attributed.compactMap(\.displaySpeakerLabel).first
            } else {
                attributed = segments
            }
            committedSegments.append(contentsOf: attributed)
        }
        if let tSegs = translatedSegments, !tSegs.isEmpty {
            let attributed: [TranscriptSegment]
            if isDiarizationActive && !latestSpeakerSegments.isEmpty {
                let fallbackSpeaker = committedTranslatedSegments.last?.speakerId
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
            committedTranslatedSegments.append(contentsOf: attributed)
        }
        appendRollingWordsIfEligible(phrase, canContributeToPrompt: canContributeToPrompt)

        if isDiarizationActive {
            completedTranscript = TranscriptFormatter.format(segments: committedSegments)
        } else {
            if completedTranscript.isEmpty {
                completedTranscript = phrase
            } else {
                completedTranscript += "\n" + phrase
            }
        }

        if let tp = translatedPhrase, !tp.isEmpty {
            lastCommittedTranslatedPhrase = tp
            if isDiarizationActive && activeConfig.translationEnabled {
                completedTranslatedTranscript = TranscriptFormatter.format(segments: committedTranslatedSegments)
            } else {
                if completedTranslatedTranscript.isEmpty {
                    completedTranslatedTranscript = tp
                } else {
                    completedTranslatedTranscript += "\n" + tp
                }
            }
        }
        let currentMode = activeAudioSource?.mode ?? .microphone
        stateLock.unlock()

 //1. Append to disk via atomic fsync
        sessionWriter?.appendTranscript(phrase: phrase, timestamp: Date(), source: currentMode, speaker: speakerLabel)
        if let tp = translatedPhrase, !tp.isEmpty {
            sessionWriter?.appendTranslation(phrase: tp, timestamp: Date(), source: currentMode, speaker: speakerLabel)
        }

 //3. Update UI Published values
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.transparencyAlert != nil {
                self.transparencyAlert = nil
                self.onTransparencyAlert?(nil)
            }
            if self.isDiarizationActive {
                self.currentTranscript = self.completedTranscript
            } else {
                if self.currentTranscript.isEmpty {
                    self.currentTranscript = phrase
                } else {
                    self.currentTranscript += "\n" + phrase
                }
            }
            self.interimPhrase = ""

            if let tp = translatedPhrase, !tp.isEmpty {
                if self.isDiarizationActive {
                    self.currentTranslatedTranscript = self.completedTranslatedTranscript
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
        self.latestSpeakerSegments = segments
        self.diarizedPrefixEnd = prefixEnd

 //Match clusters by time overlap with previous labeled intervals
        var foldedClusters = Set<String>()
        let (newMap, newIntervals) = TranscriptFormatter.matchClustersByOverlap(
            speakerSegments: segments,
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
        let distinctClusters = Set(segments.map(\.speakerId))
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
                self.lastAttributedPrefixEnd = prefixEnd
                self.consecutiveLowerCountPasses = 0
            }
            if !committedSegments.isEmpty {
                self.committedSegments = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: self.committedSegments,
                    speakerSegments: segments,
                    speakerMap: newMap,
                    prefixEndTime: prefixEnd,
                    foldedClusters: foldedClusters
                )
                self.completedTranscript = TranscriptFormatter.format(segments: self.committedSegments)
            }
            if !committedTranslatedSegments.isEmpty {
                self.committedTranslatedSegments = TranscriptFormatter.mergeSpeakers(
                    transcriptSegments: self.committedTranslatedSegments,
                    speakerSegments: segments,
                    speakerMap: newMap,
                    prefixEndTime: prefixEnd,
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
                    speakerSegments: segments,
                    speakerMap: newMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: protected.last?.speakerId,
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
                    speakerSegments: segments,
                    speakerMap: newMap,
                    prefixEndTime: prefixEnd,
                    fallbackSpeaker: protected.last?.speakerId,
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

    internal func buildInitialPrompt() -> String? {
        return Self.formatInitialPrompt(rollingWords: rollingWords)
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
