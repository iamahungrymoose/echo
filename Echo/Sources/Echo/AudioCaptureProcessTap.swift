import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import Darwin
import Synchronization

public enum AudioCaptureProcessTapError: LocalizedError, Equatable {
    case processTranslationFailed(OSStatus)
    case tapCreationFailed(OSStatus)
    case tapUIDRetrievalFailed(OSStatus)
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case silenceDetected
    case cancelled
    case permissionDenied
    case streamInitFailed(String)

    public var errorDescription: String? {
        switch self {
        case .processTranslationFailed(let status):
            return "Failed to resolve process AudioObjectID for self-exclusion (OSStatus \(status))."
        case .tapCreationFailed(let status):
            return "Failed to create Core Audio Process Tap (OSStatus \(status))."
        case .tapUIDRetrievalFailed(let status):
            return "Failed to retrieve Core Audio Process Tap UID (OSStatus \(status))."
        case .aggregateDeviceCreationFailed(let status):
            return "Failed to create private aggregate audio device (OSStatus \(status))."
        case .ioProcCreationFailed(let status):
            return "Failed to install Core Audio IOProc callback (OSStatus \(status))."
        case .deviceStartFailed(let status):
            return "Failed to start Core Audio aggregate device (OSStatus \(status))."
        case .silenceDetected:
            return "System audio capture is delivering silence. Please verify Audio Capture permissions in System Settings."
        case .cancelled:
            return "Core Audio Process Tap streaming was cancelled before setup completed."
        case .permissionDenied:
            return "System audio capture permission was denied."
        case .streamInitFailed(let msg):
            return "System audio capture stream initialization failed: \(msg)"
        }
    }
}

public typealias SystemAudioCaptureError = AudioCaptureProcessTapError

/// Validated Core Audio tap stream format properties read directly from ASBD.
internal struct ValidatedTapFormat: Equatable, Sendable {
    let sampleRate: Double
    let channelCount: Int
    let isNonInterleaved: Bool
}

/// Thread-safe single-shot completion gate for asynchronous process tap start.
private final class ProcessTapStartCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let completion: @Sendable (Result<Void, Error>) -> Void

    init(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        self.completion = completion
    }

    func fire(_ result: Result<Void, Error>) {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return
        }
        fired = true
        lock.unlock()
        completion(result)
    }

    var isFired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}

// MARK: - Lock-Free Driver Ingress Ring Buffer

/// Dedicated Single-Producer Single-Consumer (SPSC) circular buffer for Core Audio IOProc thread hand-off.
/// Always stores 1-channel mono Float32 PCM at the tap's hardware sample rate.
/// Guarantees zero heap allocation, zero lock-taking, and release/acquire atomic head synchronization.
private final class TapIngressRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeHead = Atomic<Int>(0)
    private let readHead = Atomic<Int>(0)
    private let droppedBuffers = Atomic<Int>(0)

    init(capacity: Int = 131_072) {
        precondition((capacity & (capacity - 1)) == 0, "Capacity must be a power of two")
        self.capacity = capacity
        self.mask = capacity - 1
        self.storage = .allocate(capacity: capacity)
        self.storage.initialize(repeating: 0.0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    func recordDroppedBuffer() {
        _ = droppedBuffers.wrappingAdd(1, ordering: .relaxed)
    }

    /// Returns and resets the count of dropped incoming buffers.
    func readAndResetOverflowCount() -> Int {
        droppedBuffers.exchange(0, ordering: .relaxed)
    }

    /// Real-time safe write directly from raw mono PCM pointer. No locks, no heap allocations.
    @discardableResult
    func write(from pointer: UnsafePointer<Float>, count: Int) -> Bool {
        let currentRead = readHead.load(ordering: .acquiring)
        let currentWrite = writeHead.load(ordering: .relaxed)
        let available = capacity - (currentWrite - currentRead)
        guard count <= available else {
            _ = droppedBuffers.wrappingAdd(1, ordering: .relaxed)
            return false
        }

        let writeIdx = currentWrite & mask
        let firstChunk = min(count, capacity - writeIdx)
        (storage + writeIdx).update(from: pointer, count: firstChunk)

        let remainder = count - firstChunk
        if remainder > 0 {
            storage.update(from: pointer + firstChunk, count: remainder)
        }

        writeHead.store(currentWrite + count, ordering: .releasing)
        return true
    }

    /// Drains available mono samples into target destination buffer on the consumer queue.
    func readAvailable(into destination: inout [Float]) -> Int {
        let currentWrite = writeHead.load(ordering: .acquiring)
        let currentRead = readHead.load(ordering: .relaxed)
        let usableCount = currentWrite - currentRead
        guard usableCount > 0 else { return 0 }

        if destination.count < usableCount {
            destination = [Float](repeating: 0.0, count: usableCount)
        }

        let readIdx = currentRead & mask
        let firstChunk = min(usableCount, capacity - readIdx)
        destination.withUnsafeMutableBufferPointer { destPtr in
            guard let baseAddress = destPtr.baseAddress else { return }
            baseAddress.update(from: storage + readIdx, count: firstChunk)
            let remainder = usableCount - firstChunk
            if remainder > 0 {
                (baseAddress + firstChunk).update(from: storage, count: remainder)
            }
        }

        readHead.store(currentRead + usableCount, ordering: .releasing)
        return usableCount
    }

    /// Must only be called when the IOProc producer is guaranteed stopped.
    func reset() {
        writeHead.store(0, ordering: .relaxed)
        readHead.store(0, ordering: .relaxed)
        droppedBuffers.store(0, ordering: .relaxed)
    }
}

/// Native driverless system audio capture using macOS Core Audio Process Taps (CATapDescription).
/// Needs no Screen Recording permission (only NSAudioCaptureUsageDescription).
///
/// Features:
/// - Tap-only private Core Audio aggregate device (avoids forcing output isRunningSomewhere = true on idle
///   and avoids stream-index collisions on bidirectional Bluetooth headsets like AirPods).
/// - Strict real-time safe downmix + lock-free SPSC atomic ring buffer hand-off.
/// - Continuous AVAudioConverter resampling (.noDataNow) to 16,000 Hz mono Float32.
/// - Serialized captureQueue lifecycle with generation tokens and strict HAL teardown ordering.
/// - Format / route-change listener with 500 ms debounce and sticky hasEverReceivedAudio watchdog guard.
public final class AudioCaptureProcessTap: NSObject, AudioInputSource, @unchecked Sendable {
    private static let captureQueueKey = DispatchSpecificKey<UInt8>()
    private static let minimumScratchFrames = 8192

    private let targetFormat: AVAudioFormat
    private let captureQueue = DispatchQueue(label: "com.projectecho.Echo.AudioCaptureProcessTapQueue", qos: .userInitiated)
    private let stateLock = NSLock()
    private let converterLock = NSLock()

    // Core Audio resource tracking (mutated only on captureQueue)
    private var activeTapID: AudioObjectID = 0
    private var activeAggregateDeviceID: AudioDeviceID = 0
    private var activeIOProcID: AudioDeviceIOProcID?
    private var isStreamingActive: Bool = false
    private var isDeviceStarted: Bool = false

    // Property listener blocks (installed/removed on captureQueue)
    private var tapFormatListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var listenerTapID: AudioObjectID = 0

    // Real-time driver ingress buffer, scratch buffer, and signal source
    private let ingressBuffer = TapIngressRingBuffer(capacity: 131_072)
    private var ingressSignalSource: DispatchSourceUserDataAdd?
    private let isStreamingActiveFlag = Atomic<UInt8>(0)
    private let tapGeneration = Atomic<UInt64>(0)
    private var rtMonoScratchBuffer: UnsafeMutableBufferPointer<Float>
    private var ingressDrainBuffer: [Float] = [Float](repeating: 0.0, count: 8192)

    // Real-time lock-free telemetry counters
    private let rawIOProcCallbacks = Atomic<Int>(0)
    private let rawIOProcFrames = Atomic<Int>(0)
    private let rawNonZeroBuffers = Atomic<Int>(0)

    // Validated tap format (immutable while IOProc is running)
    private var tapSampleRate: Double = 48000.0
    private var tapChannelCount: Int = 2
    private var tapIsNonInterleaved: Bool = false

    // Resampling state
    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?

    // Watchdog, route debounce, and silence monitoring
    private var pendingStartGate: ProcessTapStartCompletionGate?
    private var watchdogWorkItem: DispatchWorkItem?
    private var routeDebounceWorkItem: DispatchWorkItem?
    private var nonSilentFrameCount: Int = 0
    private var silenceWatchdogFired: Bool = false
    private var hasEverReceivedAudio: Bool = false
    private var drainCallbackCount: Int = 0
    private var lastPeakAmplitude: Float = 0.0

    /// Injected query for output device running state (defaults to reading Core Audio).
    internal var isOutputRunning: () -> Bool = {
        guard let defaultOutputID = AudioCaptureProcessTap.getDefaultOutputDeviceID() else {
            return true // fail-closed if no default output device
        }
        return AudioCaptureProcessTap.isDeviceRunningSomewhere(deviceID: defaultOutputID)
    }

    /// Injected query for default output device UID (used for diagnostics; overrideable in hermetic tests).
    internal var defaultOutputUIDProvider: () -> String? = {
        guard let defaultOutputID = AudioCaptureProcessTap.getDefaultOutputDeviceID() else {
            return nil
        }
        return AudioCaptureProcessTap.getDeviceUID(for: defaultOutputID)
    }

    /// Optional hermetic test seams to bypass real Core Audio HAL setup/teardown.
    internal var setupTapOverride: (() -> Result<Void, Error>)?
    internal var teardownTapOverride: (() -> Void)?

    internal var silenceWatchdogTimeout: TimeInterval = 5.0
    internal var routeChangeDebounceInterval: TimeInterval = 0.5

    public let mode: AudioInputMode = .systemAudio

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStreamingActive
    }

    private var _onAudioLevel: (@Sendable (Float, Float) -> Void)?
    private var _onSamplesCaptured: (@Sendable ([Float]) -> Void)?
    private var _onError: (@Sendable (Error) -> Void)?
    private var _onWaitingForAudio: (@Sendable () -> Void)?

    public var onWaitingForAudio: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onWaitingForAudio
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _onWaitingForAudio = newValue
        }
    }

    public var onAudioLevel: (@Sendable (Float, Float) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onAudioLevel
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _onAudioLevel = newValue
        }
    }

    public var onSamplesCaptured: (@Sendable ([Float]) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onSamplesCaptured
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _onSamplesCaptured = newValue
        }
    }

    public var onError: (@Sendable (Error) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onError
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _onError = newValue
        }
    }

    public override init() {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000.0, channels: 1, interleaved: false) else {
            fatalError("Failed to initialize target 16kHz mono Float32 audio format")
        }
        self.targetFormat = format
        let scratchPtr = UnsafeMutablePointer<Float>.allocate(capacity: Self.minimumScratchFrames)
        scratchPtr.initialize(repeating: 0.0, count: Self.minimumScratchFrames)
        self.rtMonoScratchBuffer = UnsafeMutableBufferPointer(start: scratchPtr, count: Self.minimumScratchFrames)
        super.init()
        captureQueue.setSpecific(key: Self.captureQueueKey, value: 1)
    }

    deinit {
        stopStreaming()
        rtMonoScratchBuffer.baseAddress?.deallocate()
    }

    private func runOnCaptureQueueSync(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.captureQueueKey) != nil {
            body()
        } else {
            captureQueue.sync(execute: body)
        }
    }

    private func deliverErrorAsync(_ error: Error) {
        stateLock.lock()
        let errCallback = _onError
        stateLock.unlock()
        guard let errCallback = errCallback else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            errCallback(error)
        }
    }

    // MARK: - Pure Validation & Downmix Helpers

    /// Validates that a Core Audio ASBD is native-endian packed Linear PCM Float32 with valid frame stride.
    internal static func validateTapASBD(_ asbd: AudioStreamBasicDescription) -> Result<ValidatedTapFormat, AudioCaptureProcessTapError> {
        guard asbd.mFormatID == kAudioFormatLinearPCM else {
            return .failure(.streamInitFailed("Unsupported tap formatID \(asbd.mFormatID) (expected Linear PCM)."))
        }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isPacked = (asbd.mFormatFlags & kAudioFormatFlagIsPacked) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        guard isFloat else {
            return .failure(.streamInitFailed("Unsupported tap format: not Float32 (flags: \(asbd.mFormatFlags))."))
        }
        guard !isBigEndian else {
            return .failure(.streamInitFailed("Unsupported tap format: big-endian PCM is not supported."))
        }
        guard isPacked else {
            return .failure(.streamInitFailed("Unsupported tap format: non-packed PCM is not supported."))
        }
        guard asbd.mBitsPerChannel == 32 else {
            return .failure(.streamInitFailed("Unsupported tap bitsPerChannel \(asbd.mBitsPerChannel) (expected 32)."))
        }
        guard asbd.mSampleRate > 0 else {
            return .failure(.streamInitFailed("Invalid tap sample rate \(asbd.mSampleRate)."))
        }
        guard asbd.mChannelsPerFrame > 0 else {
            return .failure(.streamInitFailed("Invalid tap channel count \(asbd.mChannelsPerFrame)."))
        }

        let expectedBytesPerFrame: UInt32 = isNonInterleaved ? 4 : (4 * asbd.mChannelsPerFrame)
        guard asbd.mBytesPerFrame == expectedBytesPerFrame, asbd.mBytesPerPacket == expectedBytesPerFrame else {
            return .failure(.streamInitFailed("Unexpected tap stride (bytesPerFrame: \(asbd.mBytesPerFrame), bytesPerPacket: \(asbd.mBytesPerPacket), expected: \(expectedBytesPerFrame))."))
        }

        return .success(ValidatedTapFormat(
            sampleRate: asbd.mSampleRate,
            channelCount: Int(asbd.mChannelsPerFrame),
            isNonInterleaved: isNonInterleaved
        ))
    }

    /// Zero-allocation, real-time safe downmix from an AudioBufferList to mono Float32.
    /// Returns the number of mono frames written, or `nil` if the buffer list is incompatible or oversized.
    internal static func downmixToMono(
        bufferList: UnsafeMutableAudioBufferListPointer,
        expectedChannelCount: Int,
        isNonInterleaved: Bool,
        destination: UnsafeMutableBufferPointer<Float>
    ) -> Int? {
        guard expectedChannelCount > 0, bufferList.count > 0, destination.count > 0 else {
            return nil
        }

        let floatSize = MemoryLayout<Float>.size

        if !isNonInterleaved {
            let buffer = bufferList[0]
            guard let rawPtr = buffer.mData,
                  buffer.mDataByteSize > 0,
                  Int(buffer.mDataByteSize) % floatSize == 0,
                  Int(buffer.mNumberChannels) == expectedChannelCount else {
                return nil
            }
            let totalFloats = Int(buffer.mDataByteSize) / floatSize
            guard totalFloats % expectedChannelCount == 0 else { return nil }
            let frameCount = totalFloats / expectedChannelCount
            guard frameCount > 0, frameCount <= destination.count else { return nil }

            let src = rawPtr.assumingMemoryBound(to: Float.self)
            if expectedChannelCount == 1 {
                for i in 0..<frameCount {
                    destination[i] = src[i]
                }
            } else if expectedChannelCount == 2 {
                for i in 0..<frameCount {
                    destination[i] = (src[i * 2] + src[i * 2 + 1]) * 0.5
                }
            } else {
                let scale = 1.0 / Float(expectedChannelCount)
                for i in 0..<frameCount {
                    var sum: Float = 0.0
                    let base = i * expectedChannelCount
                    for ch in 0..<expectedChannelCount {
                        sum += src[base + ch]
                    }
                    destination[i] = sum * scale
                }
            }
            return frameCount
        } else {
            guard bufferList.count >= expectedChannelCount else { return nil }

            var frameCount = Int.max
            for ch in 0..<expectedChannelCount {
                let buffer = bufferList[ch]
                guard buffer.mData != nil,
                      buffer.mDataByteSize > 0,
                      Int(buffer.mDataByteSize) % floatSize == 0,
                      Int(buffer.mNumberChannels) == 1 else {
                    return nil
                }
                let chFrames = Int(buffer.mDataByteSize) / floatSize
                if chFrames < frameCount {
                    frameCount = chFrames
                }
            }

            guard frameCount > 0, frameCount <= destination.count else { return nil }

            if expectedChannelCount == 1 {
                guard let rawPtr = bufferList[0].mData else { return nil }
                let src = rawPtr.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    destination[i] = src[i]
                }
            } else if expectedChannelCount == 2 {
                guard let leftRaw = bufferList[0].mData, let rightRaw = bufferList[1].mData else { return nil }
                let left = leftRaw.assumingMemoryBound(to: Float.self)
                let right = rightRaw.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    destination[i] = (left[i] + right[i]) * 0.5
                }
            } else {
                let scale = 1.0 / Float(expectedChannelCount)
                for i in 0..<frameCount {
                    destination[i] = 0.0
                }
                for ch in 0..<expectedChannelCount {
                    guard let rawPtr = bufferList[ch].mData else { return nil }
                    let src = rawPtr.assumingMemoryBound(to: Float.self)
                    for i in 0..<frameCount {
                        destination[i] += src[i] * scale
                    }
                }
            }
            return frameCount
        }
    }

    // MARK: - Lifecycle (AudioInputSource)

    public func startStreaming(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        stateLock.lock()
        if isStreamingActive {
            stateLock.unlock()
            completion(.success(()))
            return
        }

        // Cancel any previous pending start gate
        let prevGate = pendingStartGate
        let gate = ProcessTapStartCompletionGate(completion)
        self.pendingStartGate = gate
        self.nonSilentFrameCount = 0
        self.silenceWatchdogFired = false
        self.hasEverReceivedAudio = false
        self.drainCallbackCount = 0
        self.lastPeakAmplitude = 0.0
        stateLock.unlock()

        prevGate?.fire(.failure(AudioCaptureProcessTapError.cancelled))

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.setupAndStartTap(gate: gate, isInternalReSetup: false)
        }
    }

    public func stopStreaming() {
        stateLock.lock()
        let gate = pendingStartGate
        pendingStartGate = nil
        stateLock.unlock()

        // Cancel in-flight start if present before blocking on captureQueue
        gate?.fire(.failure(AudioCaptureProcessTapError.cancelled))

        // Bump generation + halt RT callbacks immediately, then run ordered teardown on captureQueue
        _ = tapGeneration.wrappingAdd(1, ordering: .relaxed)
        isStreamingActiveFlag.store(0, ordering: .relaxed)

        runOnCaptureQueueSync {
            self.teardownCoreAudioResources(resetStickyAudio: true)
        }
    }

    // MARK: - Core Audio Setup & Pipeline (Always on captureQueue)

    private func setupAndStartTap(gate: ProcessTapStartCompletionGate?, isInternalReSetup: Bool) {
        if let gate = gate {
            stateLock.lock()
            guard pendingStartGate === gate else {
                stateLock.unlock()
                gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
                return
            }
            stateLock.unlock()
        }

        let currentGen = tapGeneration.wrappingAdd(1, ordering: .relaxed).newValue
        rawIOProcCallbacks.store(0, ordering: .relaxed)
        rawIOProcFrames.store(0, ordering: .relaxed)
        rawNonZeroBuffers.store(0, ordering: .relaxed)

        stateLock.lock()
        self.nonSilentFrameCount = 0
        self.silenceWatchdogFired = false
        self.drainCallbackCount = 0
        self.lastPeakAmplitude = 0.0
        stateLock.unlock()

        // Hermetic test override path (zero Core Audio HAL calls)
        if let setupOverride = setupTapOverride {
            switch setupOverride() {
            case .failure(let error):
                failSetup(gate: gate, error: error, isInternalReSetup: isInternalReSetup)
                return
            case .success:
                stateLock.lock()
                if let gate = gate, pendingStartGate !== gate {
                    stateLock.unlock()
                    teardownCoreAudioResources(resetStickyAudio: !isInternalReSetup)
                    gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
                    return
                }
                self.isStreamingActive = true
                if gate != nil {
                    self.pendingStartGate = nil
                }
                stateLock.unlock()
                isStreamingActiveFlag.store(1, ordering: .relaxed)
                gate?.fire(.success(()))
                armSilenceWatchdog(generation: currentGen)
                return
            }
        }

        // 1. Resolve current PID to AudioObjectID for self-exclusion
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let selfAudioObjectID = Self.resolveProcessAudioObjectID(forPID: currentPID)

        // 2. Create stereo global CATapDescription excluding Echo itself
        var excludedProcesses: [AudioObjectID] = []
        if let selfAudioObjectID = selfAudioObjectID {
            excludedProcesses.append(selfAudioObjectID)
        }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tapDesc.isPrivate = true

        // 3. Create Process Tap
        var tapID: AudioObjectID = 0
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapStatus == noErr, tapID != 0 else {
            AppLogger.shared.error("Failed to create process tap (status: \(tapStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.tapCreationFailed(tapStatus), isInternalReSetup: isInternalReSetup)
            return
        }

        stateLock.lock()
        self.activeTapID = tapID
        if let gate = gate, pendingStartGate !== gate {
            stateLock.unlock()
            teardownCoreAudioResources(resetStickyAudio: !isInternalReSetup)
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

        // 4. Retrieve Tap UID
        guard let tapUID = Self.getTapUID(for: tapID) else {
            AppLogger.shared.error("Failed to retrieve tap UID", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.tapUIDRetrievalFailed(kAudioHardwareUnspecifiedError), isInternalReSetup: isInternalReSetup)
            return
        }

        // 5. Create Tap-Only Private Aggregate Device (autostart = 0, no output sub-device)
        let tapDict: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: 1
        ]
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Echo Private Tap Device",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceTapListKey: [tapDict],
            kAudioAggregateDeviceTapAutoStartKey: 0,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0
        ]

        var aggregateID: AudioDeviceID = 0
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggregateID)
        guard aggStatus == noErr, aggregateID != 0 else {
            AppLogger.shared.error("Failed to create aggregate device (status: \(aggStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.aggregateDeviceCreationFailed(aggStatus), isInternalReSetup: isInternalReSetup)
            return
        }

        stateLock.lock()
        self.activeAggregateDeviceID = aggregateID
        if let gate = gate, pendingStartGate !== gate {
            stateLock.unlock()
            teardownCoreAudioResources(resetStickyAudio: !isInternalReSetup)
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

        // 6. Query and Validate Tap ASBD (fail-closed; no silent 48 kHz/2ch fallback)
        let rawASBD: AudioStreamBasicDescription?
        if let tapASBD = Self.getTapFormat(for: tapID), tapASBD.mSampleRate > 0 {
            rawASBD = tapASBD
        } else {
            rawASBD = Self.getAggregateInputFormat(for: aggregateID)
        }

        guard let asbd = rawASBD else {
            let msg = "Could not query Core Audio tap or aggregate input stream format."
            AppLogger.shared.error(msg, subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.streamInitFailed(msg), isInternalReSetup: isInternalReSetup)
            return
        }

        let validatedFormat: ValidatedTapFormat
        switch Self.validateTapASBD(asbd) {
        case .success(let fmt):
            validatedFormat = fmt
        case .failure(let err):
            AppLogger.shared.error("Invalid tap ASBD: \(err.localizedDescription)", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: err, isInternalReSetup: isInternalReSetup)
            return
        }

        // Format fields are immutable while IOProc is running
        self.tapSampleRate = validatedFormat.sampleRate
        self.tapChannelCount = validatedFormat.channelCount
        self.tapIsNonInterleaved = validatedFormat.isNonInterleaved

        // Ensure fixed-size RT mono scratch buffer covers max IOProc frame size (floored at 8192)
        let maxFrames = max(Self.minimumScratchFrames, Self.getMaxBufferFrameSize(for: aggregateID) ?? Self.minimumScratchFrames)
        if rtMonoScratchBuffer.count < maxFrames {
            rtMonoScratchBuffer.baseAddress?.deallocate()
            let newPtr = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            newPtr.initialize(repeating: 0.0, count: maxFrames)
            rtMonoScratchBuffer = UnsafeMutableBufferPointer(start: newPtr, count: maxFrames)
        }

        // 7. Install IOProc
        var ioProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(aggregateID, { (_, _, inInputData, _, _, _, inClientData) -> OSStatus in
            guard let inClientData = inClientData else { return noErr }
            let tap = Unmanaged<AudioCaptureProcessTap>.fromOpaque(inClientData).takeUnretainedValue()
            tap.handleIOProcData(inInputData: inInputData)
            return noErr
        }, Unmanaged.passUnretained(self).toOpaque(), &ioProcID)

        guard procStatus == noErr, let proc = ioProcID else {
            AppLogger.shared.error("Failed to create IOProc (status: \(procStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.ioProcCreationFailed(procStatus), isInternalReSetup: isInternalReSetup)
            return
        }

        stateLock.lock()
        self.activeIOProcID = proc
        if let gate = gate, pendingStartGate !== gate {
            stateLock.unlock()
            teardownCoreAudioResources(resetStickyAudio: !isInternalReSetup)
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

        // 8. Prepare ingress buffer, resampler, and signal source before starting IOProc
        self.ingressBuffer.reset()
        self.resetConverter()
        let signalSource = DispatchSource.makeUserDataAddSource(queue: self.captureQueue)
        signalSource.setEventHandler { [weak self] in
            self?.drainIngressBuffer()
        }
        signalSource.resume()
        self.ingressSignalSource = signalSource
        self.isStreamingActiveFlag.store(1, ordering: .releasing)

        // 9. Start Aggregate Device
        let startStatus = AudioDeviceStart(aggregateID, proc)
        guard startStatus == noErr else {
            self.isStreamingActiveFlag.store(0, ordering: .relaxed)
            AppLogger.shared.error("Failed to start aggregate device (status: \(startStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.deviceStartFailed(startStatus), isInternalReSetup: isInternalReSetup)
            return
        }

        stateLock.lock()
        if let gate = gate, pendingStartGate !== gate {
            self.isDeviceStarted = true
            stateLock.unlock()
            teardownCoreAudioResources(resetStickyAudio: !isInternalReSetup)
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        self.isDeviceStarted = true
        self.isStreamingActive = true
        if gate != nil {
            self.pendingStartGate = nil
        }
        stateLock.unlock()

        // 10. Install format / route-change property listeners
        installPropertyListeners(tapID: tapID, generation: currentGen)

        AppLogger.shared.info(
            "AudioCaptureProcessTap started (TapID: \(tapID), AggregateID: \(aggregateID), rate: \(Int(validatedFormat.sampleRate))Hz, ch: \(validatedFormat.channelCount), nonInterleaved: \(validatedFormat.isNonInterleaved), scratchFrames: \(rtMonoScratchBuffer.count))",
            subsystem: "AudioCaptureProcessTap"
        )
        gate?.fire(.success(()))

        // 11. Arm 5-second silence watchdog bound to currentGen
        armSilenceWatchdog(generation: currentGen)
    }

    private func failSetup(gate: ProcessTapStartCompletionGate?, error: Error, isInternalReSetup: Bool) {
        teardownCoreAudioResources(resetStickyAudio: !isInternalReSetup)
        if let gate = gate {
            gate.fire(.failure(error))
        } else if isInternalReSetup {
            deliverErrorAsync(error)
        }
    }

    /// Strict ordered teardown on captureQueue:
    /// 1. Bump tapGeneration, cancel pending work items, clear isStreamingActiveFlag
    /// 2. AudioDeviceStop
    /// 3. AudioDeviceDestroyIOProcID (IOProc is now guaranteed quiescent)
    /// 4. Remove Core Audio property listeners
    /// 5. Cancel & nil ingressSignalSource
    /// 6. AudioHardwareDestroyAggregateDevice
    /// 7. AudioHardwareDestroyProcessTap
    /// 8. Synchronously reset ingressBuffer and resampler state
    private func teardownCoreAudioResources(resetStickyAudio: Bool) {
        _ = tapGeneration.wrappingAdd(1, ordering: .relaxed)
        isStreamingActiveFlag.store(0, ordering: .relaxed)

        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        routeDebounceWorkItem?.cancel()
        routeDebounceWorkItem = nil

        stateLock.lock()
        let aggID = self.activeAggregateDeviceID
        let procID = self.activeIOProcID
        let tapID = self.activeTapID
        let wasStarted = self.isDeviceStarted
        let drainCount = self.drainCallbackCount
        let peak = self.lastPeakAmplitude

        self.isDeviceStarted = false
        self.activeIOProcID = nil
        self.activeAggregateDeviceID = 0
        self.activeTapID = 0
        self.isStreamingActive = false
        if resetStickyAudio {
            self.hasEverReceivedAudio = false
        }
        stateLock.unlock()

        if let teardownOverride = teardownTapOverride {
            teardownOverride()
        }

        // 2. Stop audio device
        if wasStarted, aggID != 0, let proc = procID {
            let stopStatus = AudioDeviceStop(aggID, proc)
            if stopStatus != noErr {
                AppLogger.shared.debug("AudioDeviceStop returned status: \(stopStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

        // 3. Destroy IOProc callback (guarantees no IOProc callback executes after this returns)
        if aggID != 0, let proc = procID {
            let destroyProcStatus = AudioDeviceDestroyIOProcID(aggID, proc)
            if destroyProcStatus != noErr {
                AppLogger.shared.debug("AudioDeviceDestroyIOProcID returned status: \(destroyProcStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

        // 4. Remove Core Audio property listeners
        removePropertyListeners()

        // 5. Cancel and nil ingress signal source (safe now that IOProc is destroyed)
        let sourceToCancel = self.ingressSignalSource
        self.ingressSignalSource = nil
        sourceToCancel?.cancel()

        // 6. Destroy aggregate device
        if aggID != 0 {
            let destroyAggStatus = AudioHardwareDestroyAggregateDevice(aggID)
            if destroyAggStatus != noErr {
                AppLogger.shared.debug("AudioHardwareDestroyAggregateDevice returned status: \(destroyAggStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

        // 7. Destroy process tap
        if tapID != 0 {
            let destroyTapStatus = AudioHardwareDestroyProcessTap(tapID)
            if destroyTapStatus != noErr {
                AppLogger.shared.debug("AudioHardwareDestroyProcessTap returned status: \(destroyTapStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

        // 8. Synchronously reset ingress ring buffer and cached resampler state
        let rawCallbacks = rawIOProcCallbacks.load(ordering: .relaxed)
        let rawFrames = rawIOProcFrames.load(ordering: .relaxed)
        let rawNonZero = rawNonZeroBuffers.load(ordering: .relaxed)
        let dropped = ingressBuffer.readAndResetOverflowCount()
        ingressBuffer.reset()
        resetConverter()

        if aggID != 0 || tapID != 0 {
            AppLogger.shared.debug(
                "AudioCaptureProcessTap torn down (rawIOProc: \(rawCallbacks), rawFrames: \(rawFrames), rawNonZero: \(rawNonZero), drainCallbacks: \(drainCount), dropped: \(dropped), peak: \(String(format: "%.4f", peak)))",
                subsystem: "AudioCaptureProcessTap"
            )
        }
    }

    // MARK: - Format & Route-Change Listeners (captureQueue)

    private func installPropertyListeners(tapID: AudioObjectID, generation: UInt64) {
        removePropertyListeners()

        var tapFormatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let formatBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRouteOrFormatReSetup(expectedGeneration: generation, reason: "kAudioTapPropertyFormat")
        }
        if AudioObjectAddPropertyListenerBlock(tapID, &tapFormatAddr, captureQueue, formatBlock) == noErr {
            self.tapFormatListenerBlock = formatBlock
            self.listenerTapID = tapID
        }

        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let routeBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRouteOrFormatReSetup(expectedGeneration: generation, reason: "kAudioHardwarePropertyDefaultOutputDevice")
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutAddr, captureQueue, routeBlock) == noErr {
            self.defaultOutputListenerBlock = routeBlock
        }
    }

    private func removePropertyListeners() {
        if let formatBlock = tapFormatListenerBlock, listenerTapID != 0 {
            var tapFormatAddr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listenerTapID, &tapFormatAddr, captureQueue, formatBlock)
        }
        tapFormatListenerBlock = nil
        listenerTapID = 0

        if let routeBlock = defaultOutputListenerBlock {
            var defaultOutAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutAddr, captureQueue, routeBlock)
        }
        defaultOutputListenerBlock = nil
    }

    internal func scheduleRouteOrFormatReSetup(expectedGeneration: UInt64, reason: String) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.tapGeneration.load(ordering: .relaxed) == expectedGeneration else { return }
            self.stateLock.lock()
            let active = self.isStreamingActive
            self.stateLock.unlock()
            guard active else { return }

            self.routeDebounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                guard self.tapGeneration.load(ordering: .relaxed) == expectedGeneration else { return }
                self.stateLock.lock()
                let stillActive = self.isStreamingActive
                self.stateLock.unlock()
                guard stillActive else { return }

                AppLogger.shared.info("AudioCaptureProcessTap route/format change detected (\(reason)); restarting tap cleanly.", subsystem: "AudioCaptureProcessTap")
                self.teardownCoreAudioResources(resetStickyAudio: false)
                self.setupAndStartTap(gate: nil, isInternalReSetup: true)
            }
            self.routeDebounceWorkItem = item
            self.captureQueue.asyncAfter(deadline: .now() + self.routeChangeDebounceInterval, execute: item)
        }
    }

    // MARK: - Audio IOProc Data Handling

    /// Real-time Core Audio IOProc callback.
    /// Strictly lock-free, zero-allocation, and non-blocking: validates & downmixes into fixed scratch buffer,
    /// writes mono Float32 into the SPSC atomic ring buffer, and signals captureQueue.
    private func handleIOProcData(inInputData: UnsafePointer<AudioBufferList>) {
        guard isStreamingActiveFlag.load(ordering: .acquiring) == 1 else { return }
        guard let signalSource = self.ingressSignalSource else { return }

        _ = rawIOProcCallbacks.wrappingAdd(1, ordering: .relaxed)

        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let frameCount = Self.downmixToMono(
            bufferList: bufferList,
            expectedChannelCount: tapChannelCount,
            isNonInterleaved: tapIsNonInterleaved,
            destination: rtMonoScratchBuffer
        ), let scratchBase = rtMonoScratchBuffer.baseAddress else {
            ingressBuffer.recordDroppedBuffer()
            return
        }

        _ = rawIOProcFrames.wrappingAdd(frameCount, ordering: .relaxed)

        var hasSignal = false
        for i in 0..<frameCount {
            if abs(scratchBase[i]) > 0.0001 {
                hasSignal = true
                break
            }
        }
        if hasSignal {
            _ = rawNonZeroBuffers.wrappingAdd(1, ordering: .relaxed)
        }

        if ingressBuffer.write(from: scratchBase, count: frameCount) {
            signalSource.add(data: 1)
        }
    }

    /// Consumer event handler running asynchronously on captureQueue.
    /// Handles resampling to 16 kHz, silence tracking, and client callbacks off the real-time audio thread.
    private func drainIngressBuffer() {
        let drops = ingressBuffer.readAndResetOverflowCount()
        if drops > 0 {
            AppLogger.shared.warn("Process tap ingress ring buffer overflow or incompatible layout: dropped \(drops) buffer(s)", subsystem: "AudioCaptureProcessTap")
        }

        let frameCount = ingressBuffer.readAvailable(into: &ingressDrainBuffer)
        guard frameCount > 0 else { return }

        let monoSlice = Array(ingressDrainBuffer[0..<frameCount])

        guard let resampled = resampleTo16kHz(monoSamples: monoSlice, inputSampleRate: tapSampleRate), !resampled.isEmpty else {
            return
        }

        let (rms, peakVal) = AudioMetering.calculate(resampled)

        stateLock.lock()
        drainCallbackCount += 1
        if peakVal > self.lastPeakAmplitude {
            self.lastPeakAmplitude = peakVal
        }
        if peakVal > 0.0001 || rms > 0.0001 {
            nonSilentFrameCount += resampled.count
            hasEverReceivedAudio = true
        }
        let levelCallback = _onAudioLevel
        let samplesCallback = _onSamplesCaptured
        stateLock.unlock()

        levelCallback?(rms, peakVal)
        samplesCallback?(resampled)
    }

    // MARK: - Resampling Helper

    private func resetConverter() {
        converterLock.lock()
        converter?.reset()
        converter = nil
        lastInputFormat = nil
        converterLock.unlock()
    }

    public func resampleTo16kHz(monoSamples: [Float], inputSampleRate: Double) -> [Float]? {
        guard !monoSamples.isEmpty, inputSampleRate > 0 else { return nil }
        if abs(inputSampleRate - 16000.0) < 1.0 {
            return monoSamples
        }

        converterLock.lock()
        defer { converterLock.unlock() }

        guard let inputFormat = AVAudioFormat(standardFormatWithSampleRate: inputSampleRate, channels: 1) else {
            return nil
        }

        if converter == nil || lastInputFormat != inputFormat {
            guard let newConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                AppLogger.shared.error("Failed to create AVAudioConverter from \(inputFormat) to \(targetFormat)", subsystem: "AudioCaptureProcessTap")
                return nil
            }
            self.converter = newConverter
            self.lastInputFormat = inputFormat
        }

        guard let converter = self.converter else { return nil }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(monoSamples.count)) else {
            return nil
        }
        inputBuffer.frameLength = AVAudioFrameCount(monoSamples.count)
        if let dest = inputBuffer.floatChannelData?[0] {
            dest.update(from: monoSamples, count: monoSamples.count)
        }

        let sampleRateRatio = 16000.0 / inputSampleRate
        let outputCapacity = AVAudioFrameCount(Double(monoSamples.count) * sampleRateRatio) + 128
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return nil
        }

        var isConsumed = false
        var conversionError: NSError?

        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if isConsumed {
                // Use .noDataNow (not .endOfStream) so the cached converter stays active across live callbacks
                outStatus.pointee = .noDataNow
                return nil
            }
            isConsumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        let status = converter.convert(to: outputBuffer, error: &conversionError, withInputFrom: inputBlock)
        if status == .haveData || status == .inputRanDry {
            guard let floatData = outputBuffer.floatChannelData?[0] else { return nil }
            let frameCount = Int(outputBuffer.frameLength)
            return Array(UnsafeBufferPointer(start: floatData, count: frameCount))
        }

        return nil
    }

    // MARK: - Silence Watchdog

    internal func armSilenceWatchdog(generation: UInt64? = nil) {
        let expectedGen = generation ?? tapGeneration.load(ordering: .relaxed)
        let timeout = silenceWatchdogTimeout
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.tapGeneration.load(ordering: .relaxed) == expectedGen else { return }

            self.stateLock.lock()
            guard self.isStreamingActive, !self.silenceWatchdogFired else {
                self.stateLock.unlock()
                return
            }
            let frames = self.nonSilentFrameCount
            let drainCount = self.drainCallbackCount
            let peak = self.lastPeakAmplitude
            let everHadAudio = self.hasEverReceivedAudio
            let waitingCallback = self._onWaitingForAudio
            self.stateLock.unlock()

            guard frames == 0 else { return }

            let devUID = self.defaultOutputUIDProvider() ?? "None"
            let isRunning = self.isOutputRunning()
            let rawCallbacks = self.rawIOProcCallbacks.load(ordering: .relaxed)
            let rawFrames = self.rawIOProcFrames.load(ordering: .relaxed)
            let rawNonZero = self.rawNonZeroBuffers.load(ordering: .relaxed)

            // If output is idle OR this session already proved Audio Capture works (post-route-change silence),
            // emit waiting-for-audio and keep waiting instead of aborting.
            if !isRunning || everHadAudio {
                AppLogger.shared.info(
                    "AudioCaptureProcessTap waiting for audio (isRunning: \(isRunning), everHadAudio: \(everHadAudio), dev: [\(devUID)], rawIOProc: \(rawCallbacks), rawFrames: \(rawFrames), drain: \(drainCount))",
                    subsystem: "AudioCaptureProcessTap"
                )
                waitingCallback?()
                self.armSilenceWatchdog(generation: expectedGen)
                return
            }

            // Output is active and zero non-silent frames were ever captured -> fail closed
            self.stateLock.lock()
            guard self.isStreamingActive, !self.silenceWatchdogFired else {
                self.stateLock.unlock()
                return
            }
            self.silenceWatchdogFired = true
            self.stateLock.unlock()

            AppLogger.shared.error(
                "AudioCaptureProcessTap \(timeout)s silence watchdog triggered: output is active (isRunning: true, dev: [\(devUID)]) but zero non-silent frames captured (rawIOProc: \(rawCallbacks), rawFrames: \(rawFrames), rawNonZero: \(rawNonZero), drain: \(drainCount), peak: \(peak)). Check Audio Capture permissions.",
                subsystem: "AudioCaptureProcessTap"
            )
            self.teardownCoreAudioResources(resetStickyAudio: true)
            self.deliverErrorAsync(AudioCaptureProcessTapError.silenceDetected)
        }

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.tapGeneration.load(ordering: .relaxed) == expectedGen else { return }
            self.watchdogWorkItem?.cancel()
            self.watchdogWorkItem = item
            self.captureQueue.asyncAfter(deadline: .now() + timeout, execute: item)
        }
    }

    internal func setStreamingActiveForTesting(_ active: Bool, hasEverReceivedAudio: Bool = false) {
        stateLock.lock()
        isStreamingActive = active
        self.hasEverReceivedAudio = hasEverReceivedAudio
        if !active {
            silenceWatchdogFired = false
        }
        stateLock.unlock()
    }

    internal func currentTapGenerationForTesting() -> UInt64 {
        tapGeneration.load(ordering: .relaxed)
    }

    // MARK: - Core Audio Property Helpers

    /// Generic helper to query a Core Audio property with configurable scope and element.
    public static func readProperty<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        defaultValue: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        var val = defaultValue
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &val)
        guard status == noErr else { return nil }
        return val
    }

    /// Translates a PID to its Core Audio AudioObjectID.
    public static func resolveProcessAudioObjectID(forPID pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var targetPID = pid
        var processObjectID: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &targetPID,
            &size,
            &processObjectID
        )
        guard status == noErr, processObjectID != 0 else {
            return nil
        }
        return processObjectID
    }

    /// Queries the unique identifier string for a Core Audio tap object.
    public static func getTapUID(for tapID: AudioObjectID) -> String? {
        guard let unmanaged: Unmanaged<CFString>? = readProperty(
            objectID: tapID,
            selector: kAudioTapPropertyUID,
            defaultValue: nil
        ), let cf = unmanaged else { return nil }
        return cf.takeRetainedValue() as String
    }

    /// Queries the stream basic description format for a Core Audio tap object.
    public static func getTapFormat(for tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        readProperty(
            objectID: tapID,
            selector: kAudioTapPropertyFormat,
            defaultValue: AudioStreamBasicDescription()
        )
    }

    /// Fallback query for the aggregate device's input stream format.
    public static func getAggregateInputFormat(for aggregateID: AudioDeviceID) -> AudioStreamBasicDescription? {
        readProperty(
            objectID: aggregateID,
            selector: kAudioDevicePropertyStreamFormat,
            scope: kAudioObjectPropertyScopeInput,
            element: kAudioObjectPropertyElementMain,
            defaultValue: AudioStreamBasicDescription()
        )
    }

    /// Queries the maximum buffer frame size supported by a Core Audio device.
    public static func getMaxBufferFrameSize(for deviceID: AudioDeviceID) -> Int? {
        guard let range: AudioValueRange = readProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSizeRange,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain,
            defaultValue: AudioValueRange(mMinimum: 0, mMaximum: 0)
        ), range.mMaximum > 0 else {
            return nil
        }
        return Int(range.mMaximum)
    }

    // MARK: - Core Audio Device Helpers

    /// Queries the default system output device ID.
    public static func getDefaultOutputDeviceID() -> AudioDeviceID? {
        let id: AudioDeviceID? = readProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            defaultValue: 0
        )
        guard let devID = id, devID != 0 else { return nil }
        return devID
    }

    /// Queries the unique identifier string for a Core Audio device.
    public static func getDeviceUID(for deviceID: AudioDeviceID) -> String? {
        guard let unmanaged: Unmanaged<CFString>? = readProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceUID,
            defaultValue: nil
        ), let cf = unmanaged else { return nil }
        return cf.takeRetainedValue() as String
    }

    /// Checks whether audio is currently playing through the device.
    /// Fails closed: if the property read fails, treats as running (true).
    public static func isDeviceRunningSomewhere(deviceID: AudioDeviceID) -> Bool {
        guard let isRunning: UInt32 = readProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            defaultValue: 0
        ) else {
            return true // fail-closed
        }
        return isRunning != 0
    }
}
