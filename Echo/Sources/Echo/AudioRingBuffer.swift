import Foundation

///A thread-safe circular PCM sample ring buffer with dynamic acoustic pause-slicing.
///
///Designed for continuous live transcription on Apple Silicon:
///- Ingests 16kHz mono Float32 audio samples directly from the microphone tap.
///- Calculates sliding RMS and peak energy using a 4-state acoustic hysteresis machine:
///`silence` -> `pendingSpeech` -> `confirmedSpeech` -> `pendingSilence`.
///- Rejects mechanical keystroke spikes (< 60ms) and suppresses start sound cue bleed.
///- Slices audio chunks dynamically on natural pauses (>= 300ms silence) within a 1.2s-3.5s window.
///- Enforces a flat memory footprint (< 2MB) by purging uncommitted leading audio and committed chunks immediately.
public final class AudioRingBuffer: @unchecked Sendable {
 ///Four-state acoustic speech detection state machine.
    public enum SpeechState: Sendable, Equatable {
        case silence
        case pendingSpeech
        case confirmedSpeech
        case pendingSilence
    }

    public struct Configuration: Sendable {
        public var sampleRate: Double
        public var minChunkDuration: TimeInterval
        public var maxChunkDuration: TimeInterval
        public var silenceDwellDuration: TimeInterval
        public var speechOnsetThreshold: Float
        public var speechOffsetThreshold: Float
        public var minSpeechOnsetDuration: TimeInterval
        public var startCueGuardDuration: TimeInterval
        public var overlapDuration: TimeInterval

 ///Backward-compatible alias for speechOnsetThreshold.
        public var speechEnergyThreshold: Float {
            get { speechOnsetThreshold }
            set { speechOnsetThreshold = newValue }
        }

        public init(
            sampleRate: Double = 16000.0,
            minChunkDuration: TimeInterval = 1.2,
            maxChunkDuration: TimeInterval = 3.5,
            silenceDwellDuration: TimeInterval = 0.3,
            speechOnsetThreshold: Float = 0.002,
            speechOffsetThreshold: Float = 0.0012,
            minSpeechOnsetDuration: TimeInterval = 0.06,
            startCueGuardDuration: TimeInterval = 0.12,
            overlapDuration: TimeInterval = 0.2
        ) {
            self.sampleRate = sampleRate
            self.minChunkDuration = minChunkDuration
            self.maxChunkDuration = maxChunkDuration
            self.silenceDwellDuration = silenceDwellDuration
            self.speechOnsetThreshold = speechOnsetThreshold
            self.speechOffsetThreshold = speechOffsetThreshold
            self.minSpeechOnsetDuration = minSpeechOnsetDuration
            self.startCueGuardDuration = startCueGuardDuration
            self.overlapDuration = overlapDuration
        }

 ///Backward-compatible initializer accepting legacy `speechEnergyThreshold`.
        public init(
            sampleRate: Double = 16000.0,
            minChunkDuration: TimeInterval = 1.2,
            maxChunkDuration: TimeInterval = 3.5,
            silenceDwellDuration: TimeInterval = 0.3,
            speechEnergyThreshold: Float,
            overlapDuration: TimeInterval = 0.2
        ) {
            self.sampleRate = sampleRate
            self.minChunkDuration = minChunkDuration
            self.maxChunkDuration = maxChunkDuration
            self.silenceDwellDuration = silenceDwellDuration
            self.speechOnsetThreshold = speechEnergyThreshold
            self.speechOffsetThreshold = speechEnergyThreshold * 0.6
            self.minSpeechOnsetDuration = 0.06
            self.startCueGuardDuration = 0.12
            self.overlapDuration = overlapDuration
        }

        public static let standard = Configuration()
    }

 ///Sliced speech chunk with absolute sample offset on the un-dropped audio stream.
    public struct Chunk: Sendable, Equatable {
        public let samples: [Float]
        public let startSample: Int64

        public init(samples: [Float], startSample: Int64) {
            self.samples = samples
            self.startSample = startSample
        }
    }

    public let config: Configuration
    private let lock = NSLock()

 //Primary sample storage
    private var samples: [Float] = []
    
 //Absolute drop counter across the buffer's lifetime
    private var _totalSamplesDropped: Int64 = 0

 //Four-state hysteresis tracking
    private var state: SpeechState = .silence
    private var pendingSpeechSamples: Int = 0
    private var pendingSilenceSamples: Int = 0
    private var cueGuardSamplesRemaining: Int = 0

    public init(config: Configuration = .standard) {
        self.config = config
    }

 ///Total number of samples dropped from the buffer across its lifetime (or since last counter reset).
    public var totalSamplesDropped: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _totalSamplesDropped
    }

 ///Total number of samples ingested across the buffer's lifetime (or since last counter reset).
    public var totalSamplesIngested: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _totalSamplesDropped + Int64(samples.count)
    }

 ///Resets the total dropped samples counter to 0 (typically at the start of a new session).
    public func resetDroppedSampleCounter() {
        lock.lock()
        defer { lock.unlock() }
        _totalSamplesDropped = 0
    }

 ///Arms an acoustic onset guard for a designated duration (default: 120ms) to ignore sound cue bleed.
    public func armStartCueGuard(duration: TimeInterval? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let dur = duration ?? config.startCueGuardDuration
        cueGuardSamplesRemaining = max(Int(dur * config.sampleRate), 0)
    }

 ///Current speech state for inspection, testing, and diagnostics.
    public var currentSpeechState: SpeechState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

 ///Indicates whether the start cue guard is currently active.
    public var isCueGuardActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cueGuardSamplesRemaining > 0
    }

 ///Appends incoming 16kHz mono Float32 audio samples and returns any ready speech chunk.
 ///
 ///- Parameter newSamples: Stream of incoming audio samples.
 ///- Returns: A sliced audio chunk ready for Whisper inference, or `nil` if audio is still accumulating.
    public func append(samples newSamples: [Float]) -> [Float]? {
        appendChunk(samples: newSamples)?.samples
    }

 ///Appends incoming 16kHz mono Float32 audio samples and returns any ready speech chunk with its absolute start sample.
    public func appendChunk(samples newSamples: [Float]) -> Chunk? {
        lock.lock()
        defer { lock.unlock() }

        guard !newSamples.isEmpty else { return nil }
        samples.append(contentsOf: newSamples)

        let minSamples = Int(config.minChunkDuration * config.sampleRate)
        let maxSamples = Int(config.maxChunkDuration * config.sampleRate)
        let silenceDwellSamples = Int(config.silenceDwellDuration * config.sampleRate)
        let minOnsetSamples = Int(config.minSpeechOnsetDuration * config.sampleRate)
        let overlapSamples = Int(config.overlapDuration * config.sampleRate)

 //1. Handle Start Cue Guard: suppress onsets during audio cue playback bleed
        if cueGuardSamplesRemaining > 0 {
            let guardReduction = min(cueGuardSamplesRemaining, newSamples.count)
            cueGuardSamplesRemaining -= guardReduction
            if state == .silence || state == .pendingSpeech {
                state = .silence
                pendingSpeechSamples = 0
                if samples.count > overlapSamples {
                    let excess = samples.count - overlapSamples
                    drop(excess)
                }
                return nil
            }
        }

 //2. Evaluate acoustic energy of the latest frame (both RMS and Peak)
        let checkCount = min(newSamples.count, samples.count)
        let startIndex = samples.count - checkCount
        let recentSlice = samples[startIndex..<samples.count]

        let (rms, peak) = calculateEnergy(recentSlice)

 //Onset check: RMS clears onset floor, or energetic vocal onset with high peak
        let isAboveOnset = rms >= config.speechOnsetThreshold ||
            (rms >= (config.speechOnsetThreshold * 0.75) && peak >= (config.speechOnsetThreshold * 4.0))

 //Offset check: RMS falls below the offset threshold (hysteresis floor)
        let isAboveOffset = rms >= config.speechOffsetThreshold

 //3. Four-State Acoustic Machine Transitions
        switch state {
        case .silence:
            if isAboveOnset {
                state = .pendingSpeech
                pendingSpeechSamples = checkCount
                if pendingSpeechSamples >= minOnsetSamples {
                    state = .confirmedSpeech
                    pendingSpeechSamples = 0
                }
            } else {
 //Discard excess leading silence beyond overlap window
                if samples.count > overlapSamples {
                    let excess = samples.count - overlapSamples
                    drop(excess)
                }
                return nil
            }

        case .pendingSpeech:
            if isAboveOnset {
                pendingSpeechSamples += checkCount
                if pendingSpeechSamples >= minOnsetSamples {
                    state = .confirmedSpeech
                    pendingSpeechSamples = 0
                }
            } else {
 //Transient acoustic spike (keystroke, click, breath pop) failed to sustain >= 60ms
                state = .silence
                pendingSpeechSamples = 0
                if samples.count > overlapSamples {
                    let excess = samples.count - overlapSamples
                    drop(excess)
                }
                return nil
            }

        case .confirmedSpeech:
            if !isAboveOffset {
                state = .pendingSilence
                pendingSilenceSamples = checkCount
                if pendingSilenceSamples >= silenceDwellSamples && samples.count >= minSamples {
                    if let chunk = extractChunk(overlapSamples: overlapSamples) {
                        if calculateRMS(chunk.samples[...]) >= config.speechOffsetThreshold {
                            return chunk
                        }
                    }
                    return nil
                }
            } else {
                pendingSilenceSamples = 0
            }

        case .pendingSilence:
            if isAboveOffset {
 //Vocal recovery: speech resumed before pause dwell completed
                state = .confirmedSpeech
                pendingSilenceSamples = 0
            } else {
                pendingSilenceSamples += checkCount
 //Trigger pause slice if silence dwell completed and minimum duration reached
                if pendingSilenceSamples >= silenceDwellSamples && samples.count >= minSamples {
                    if let chunk = extractChunk(overlapSamples: overlapSamples) {
                        if calculateRMS(chunk.samples[...]) >= config.speechOffsetThreshold {
                            return chunk
                        }
                    }
                    return nil
                }
            }
        }

 //4. Ceiling Trigger (Hit max duration ceiling without a natural pause)
        if (state == .confirmedSpeech || state == .pendingSilence) && samples.count >= maxSamples {
            let valleyCutIndex = findLowestEnergyValley(in: samples, searchWindowSecs: 1.0) ?? maxSamples
            if let chunk = extractChunk(cutIndex: valleyCutIndex, overlapSamples: overlapSamples) {
                if calculateRMS(chunk.samples[...]) >= config.speechOffsetThreshold {
                    return chunk
                }
            }
            return nil
        }

        return nil
    }

 ///Flushes any remaining audio in the buffer when a session ends.
 ///Returns samples if accumulated audio exceeds 0.5s or contains speech energy.
    public func flush() -> [Float]? {
        flushChunk()?.samples
    }

 ///Flushes any remaining audio in the buffer when a session ends, returning the Chunk with startSample.
    public func flushChunk() -> Chunk? {
        lock.lock()
        defer { lock.unlock() }

        guard !samples.isEmpty else { return nil }
        let minFloorSamples = Int(0.5 * config.sampleRate)

        let hasEnergy = calculateRMS(samples[...]) >= config.speechOffsetThreshold
        if (state == .confirmedSpeech || state == .pendingSilence || samples.count >= minFloorSamples) && hasEnergy {
            let chunkStartSample = _totalSamplesDropped
            let chunkSamples = samples
            drop(samples.count)
            state = .silence
            pendingSpeechSamples = 0
            pendingSilenceSamples = 0
            cueGuardSamplesRemaining = 0
            return Chunk(samples: chunkSamples, startSample: chunkStartSample)
        }

        drop(samples.count)
        state = .silence
        pendingSpeechSamples = 0
        pendingSilenceSamples = 0
        cueGuardSamplesRemaining = 0
        return nil
    }

 ///Clears the ring buffer completely without returning audio.
    public func reset(resetCounter: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        drop(samples.count)
        if resetCounter {
            _totalSamplesDropped = 0
        }
        state = .silence
        pendingSpeechSamples = 0
        pendingSilenceSamples = 0
        cueGuardSamplesRemaining = 0
    }

 ///Current number of accumulated samples in the buffer.
    public var currentSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

 //MARK: - Private Helpers (Must be called while lock is held)

    @discardableResult
    private func drop(_ count: Int) -> Int {
        guard count > 0 else { return 0 }
        let actual = min(count, samples.count)
        guard actual > 0 else { return 0 }
        if actual == samples.count {
            samples.removeAll(keepingCapacity: true)
        } else {
            samples.removeFirst(actual)
        }
        _totalSamplesDropped += Int64(actual)
        return actual
    }

    private func extractChunk(cutIndex: Int? = nil, overlapSamples: Int) -> Chunk? {
        let actualCut = min(cutIndex ?? samples.count, samples.count)
        guard actualCut > 0 else { return nil }

        let chunkSamples = Array(samples[0..<actualCut])
        let chunkStartSample = _totalSamplesDropped

 //Retain overlap context for the next chunk to preserve cross-boundary consonant continuity
        let retainCount = min(overlapSamples, actualCut)
        let retainStart = actualCut - retainCount

        drop(retainStart)

        state = .silence
        pendingSpeechSamples = 0
        pendingSilenceSamples = 0
        return Chunk(samples: chunkSamples, startSample: chunkStartSample)
    }

    private func calculateEnergy(_ slice: ArraySlice<Float>) -> (rms: Float, peak: Float) {
        AudioMetering.calculate(slice)
    }

    private func calculateRMS(_ slice: ArraySlice<Float>) -> Float {
        AudioMetering.calculate(slice).rms
    }

 ///Searches for the lowest acoustic energy dip in the trailing window to cut cleanly.
    private func findLowestEnergyValley(in buffer: [Float], searchWindowSecs: Double) -> Int? {
        let windowSamples = Int(searchWindowSecs * config.sampleRate)
        guard buffer.count > windowSamples else { return nil }

        let searchStart = buffer.count - windowSamples
        let step = max(Int(config.sampleRate * 0.05), 50) // 50ms steps

        var lowestRMS: Float = Float.greatestFiniteMagnitude
        var bestCutIndex: Int = buffer.count

        var i = searchStart
        while i + step <= buffer.count {
            let slice = buffer[i..<(i + step)]
            let rms = calculateRMS(slice)
            if rms < lowestRMS {
                lowestRMS = rms
                bestCutIndex = i + (step / 2)
            }
            i += step
        }

        return bestCutIndex
    }
}
