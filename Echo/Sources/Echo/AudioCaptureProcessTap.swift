import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import Darwin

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

///Thread-safe single-shot completion gate for asynchronous process tap start.
///Single-shot gate that prevents races between setup,
///watchdog timeout, and early cancellation.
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

//MARK: - Lock-Free Driver Ingress Ring Buffer

///Dedicated Single-Producer Single-Consumer (SPSC) circular buffer for Core Audio IOProc thread hand-off.
///Guarantees zero heap allocation, zero lock-taking, and zero Obj-C runtime messaging on the real-time render thread.
private final class TapIngressRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private var writeHead: Int = 0
    private var readHead: Int = 0
    private var droppedBuffers: Int = 0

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

 ///Returns and resets the count of dropped incoming buffers due to ring buffer overflow.
    func readAndResetOverflowCount() -> Int {
        let count = droppedBuffers
        if count > 0 {
            droppedBuffers = 0
        }
        return count
    }

 ///Real-time safe write directly from raw PCM pointer. No locks, no heap allocations.
    @discardableResult
    func write(from pointer: UnsafePointer<Float>, count: Int) -> Bool {
        let currentRead = readHead
        let currentWrite = writeHead
        let available = capacity - (currentWrite - currentRead)
        guard count <= available else {
 //Buffer overflow: drop frames to preserve real-time safety and increment drop counter
            droppedBuffers += 1
            OSMemoryBarrier()
            return false
        }

        let writeIdx = currentWrite & mask
        let firstChunk = min(count, capacity - writeIdx)
        (storage + writeIdx).initialize(from: pointer, count: firstChunk)

        let remainder = count - firstChunk
        if remainder > 0 {
            storage.initialize(from: pointer + firstChunk, count: remainder)
        }

        OSMemoryBarrier()
        writeHead = currentWrite + count
        return true
    }

 ///Drains available samples into target destination buffer on the consumer queue.
    func readAvailable(into destination: inout [Float], channelCount: Int) -> Int {
        let currentWrite = writeHead
        let currentRead = readHead
        let rawAvailable = currentWrite - currentRead
        guard rawAvailable > 0 else { return 0 }

 //Align available samples to whole audio frames
        let usableCount = (rawAvailable / channelCount) * channelCount
        guard usableCount > 0 else { return 0 }

        if destination.count < usableCount {
            destination = [Float](repeating: 0.0, count: usableCount)
        }

        let readIdx = currentRead & mask
        let firstChunk = min(usableCount, capacity - readIdx)
        destination.withUnsafeMutableBufferPointer { destPtr in
            guard let baseAddress = destPtr.baseAddress else { return }
            baseAddress.initialize(from: storage + readIdx, count: firstChunk)
            let remainder = usableCount - firstChunk
            if remainder > 0 {
                (baseAddress + firstChunk).initialize(from: storage, count: remainder)
            }
        }

        OSMemoryBarrier()
        readHead = currentRead + usableCount
        return usableCount
    }

    func reset() {
        writeHead = 0
        readHead = 0
        droppedBuffers = 0
    }
}


///Native driverless system audio capture using modern macOS Core Audio Process Taps (CATapDescription).
///Needs no Screen Recording permission (only NSAudioCaptureUsageDescription).
///
///Features:
///- Captures system-wide output audio while explicitly excluding Echo's own process (zero feedback/cue bleed).
///- Encases the tap inside a private Core Audio aggregate device.
///- Performs real-time sample extraction (<10ms latency) and resampling to 16,000 Hz mono Float32.
///- Fail-closed 5s silence watchdog surfaces permission denial without silent failure.
///- Strict reverse-order teardown (IOProc -> Aggregate Device -> Process Tap) guarantees zero object leaks.
public final class AudioCaptureProcessTap: NSObject, AudioInputSource, @unchecked Sendable {
    private let targetFormat: AVAudioFormat
    private let captureQueue = DispatchQueue(label: "com.projectecho.Echo.AudioCaptureProcessTapQueue", qos: .userInitiated)
    private let stateLock = NSLock()
    private let converterLock = NSLock()

 //Core Audio resource tracking
    private var activeTapID: AudioObjectID = 0
    private var activeAggregateDeviceID: AudioDeviceID = 0
    private var activeIOProcID: AudioDeviceIOProcID?
    private var isStreamingActive: Bool = false
    private var isDeviceStarted: Bool = false

 //S2: Real-time driver ingress buffer and signal source
    private let ingressBuffer = TapIngressRingBuffer(capacity: 131_072)
    private var ingressSignalSource: DispatchSourceUserDataAdd?
    private var isStreamingActiveFlag: Int32 = 0
    private var ingressDrainBuffer: [Float] = [Float](repeating: 0.0, count: 8192)
    private var stagingMonoBuffer: [Float] = [Float](repeating: 0.0, count: 4096)

 //Format & Resampling
    private var tapFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?

 //Watchdog and silence monitoring
    private var pendingStartGate: ProcessTapStartCompletionGate?
    private var nonSilentFrameCount: Int = 0
    private var silenceWatchdogFired: Bool = false
    private var ioProcCallbackCount: Int = 0
    private var lastPeakAmplitude: Float = 0.0

 ///Injected query for output device running state (defaults to reading Core Audio).
    internal var isOutputRunning: () -> Bool = {
        guard let defaultOutputID = AudioCaptureProcessTap.getDefaultOutputDeviceID() else {
            return true // fail-closed if no default output device
        }
        return AudioCaptureProcessTap.isDeviceRunningSomewhere(deviceID: defaultOutputID)
    }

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
        super.init()
    }

 //MARK: - Lifecycle (AudioInputSource)

    public func startStreaming(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        stateLock.lock()
        if isStreamingActive {
            stateLock.unlock()
            completion(.success(()))
            return
        }

 //Cancel any previous pending start gate
        pendingStartGate?.fire(.failure(AudioCaptureProcessTapError.cancelled))

        let gate = ProcessTapStartCompletionGate(completion)
        self.pendingStartGate = gate
        self.nonSilentFrameCount = 0
        self.silenceWatchdogFired = false
        self.ioProcCallbackCount = 0
        self.lastPeakAmplitude = 0.0
        stateLock.unlock()

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.setupAndStartTap(gate: gate)
        }
    }

    public func stopStreaming() {
        stateLock.lock()
        let gate = pendingStartGate
        pendingStartGate = nil
        let wasActive = isStreamingActive || isDeviceStarted || activeIOProcID != nil || activeAggregateDeviceID != 0 || activeTapID != 0
        isStreamingActive = false
        stateLock.unlock()

 //Cancel in-flight start if present
        gate?.fire(.failure(AudioCaptureProcessTapError.cancelled))

        if wasActive {
            teardownCoreAudioResources()
        }
    }

 //MARK: - Core Audio Setup & Pipeline

    private func setupAndStartTap(gate: ProcessTapStartCompletionGate) {
        stateLock.lock()
        guard pendingStartGate === gate else {
            stateLock.unlock()
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

 //1. Resolve current PID to AudioObjectID for self-exclusion
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let selfAudioObjectID = Self.resolveProcessAudioObjectID(forPID: currentPID)

 //2. Create CATapDescription
        var excludedProcesses: [AudioObjectID] = []
        if let selfAudioObjectID = selfAudioObjectID {
            excludedProcesses.append(selfAudioObjectID)
        }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tapDesc.isPrivate = true

 //3. Create Process Tap
        var tapID: AudioObjectID = 0
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapStatus == noErr, tapID != 0 else {
            AppLogger.shared.error("Failed to create process tap (status: \(tapStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.tapCreationFailed(tapStatus))
            return
        }

        stateLock.lock()
        self.activeTapID = tapID
        guard pendingStartGate === gate else {
            stateLock.unlock()
            teardownCoreAudioResources()
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

 //4. Retrieve Tap UID
        guard let tapUID = Self.getTapUID(for: tapID) else {
            AppLogger.shared.error("Failed to retrieve tap UID", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.tapUIDRetrievalFailed(kAudioHardwareUnspecifiedError))
            return
        }

 //5. Query Tap AudioStreamBasicDescription
        let asbd = Self.getTapFormat(for: tapID)
        if var asbd = asbd, let format = AVAudioFormat(streamDescription: &asbd) {
            self.tapFormat = format
        } else {
 //Default high-fidelity fallback format for macOS system output
            self.tapFormat = AVAudioFormat(standardFormatWithSampleRate: 48000.0, channels: 2)
        }

 //6. Create Private Aggregate Device (Apple reference configuration with clock sub-device)
        let tapDict: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: 1
        ]
        var aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Echo Private Tap Device",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceTapListKey: [tapDict],
            kAudioAggregateDeviceTapAutoStartKey: 1,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0
        ]

        if let defaultOutputID = Self.getDefaultOutputDeviceID(),
           let defaultOutputUID = Self.getDeviceUID(for: defaultOutputID) {
            let subDeviceDict: [String: Any] = [
                kAudioSubDeviceUIDKey: defaultOutputUID
            ]
            aggregateDesc[kAudioAggregateDeviceMainSubDeviceKey] = defaultOutputUID
            aggregateDesc[kAudioAggregateDeviceSubDeviceListKey] = [subDeviceDict]
        }

        var aggregateID: AudioDeviceID = 0
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggregateID)
        guard aggStatus == noErr, aggregateID != 0 else {
            AppLogger.shared.error("Failed to create aggregate device (status: \(aggStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.aggregateDeviceCreationFailed(aggStatus))
            return
        }

        stateLock.lock()
        self.activeAggregateDeviceID = aggregateID
        guard pendingStartGate === gate else {
            stateLock.unlock()
            teardownCoreAudioResources()
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

 //7. Install IOProc
        var ioProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(aggregateID, { (deviceID, inNow, inInputData, inInputTime, outOutputData, inOutputTime, inClientData) -> OSStatus in
            guard let inClientData = inClientData else { return noErr }
            let tap = Unmanaged<AudioCaptureProcessTap>.fromOpaque(inClientData).takeUnretainedValue()
            tap.handleIOProcData(inInputData: inInputData)
            return noErr
        }, Unmanaged.passUnretained(self).toOpaque(), &ioProcID)

        guard procStatus == noErr, let proc = ioProcID else {
            AppLogger.shared.error("Failed to create IOProc (status: \(procStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.ioProcCreationFailed(procStatus))
            return
        }

        stateLock.lock()
        self.activeIOProcID = proc
        guard pendingStartGate === gate else {
            stateLock.unlock()
            teardownCoreAudioResources()
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        stateLock.unlock()

 //8. Start Aggregate Device
        self.ingressBuffer.reset()
        let signalSource = DispatchSource.makeUserDataAddSource(queue: self.captureQueue)
        signalSource.setEventHandler { [weak self] in
            self?.drainIngressBuffer()
        }
        signalSource.resume()
        self.ingressSignalSource = signalSource
        OSMemoryBarrier()

        let startStatus = AudioDeviceStart(aggregateID, proc)
        guard startStatus == noErr else {
            AppLogger.shared.error("Failed to start aggregate device (status: \(startStatus))", subsystem: "AudioCaptureProcessTap")
            failSetup(gate: gate, error: AudioCaptureProcessTapError.deviceStartFailed(startStatus))
            return
        }

        stateLock.lock()
        guard pendingStartGate === gate else {
            self.isDeviceStarted = true
            stateLock.unlock()
            teardownCoreAudioResources()
            gate.fire(.failure(AudioCaptureProcessTapError.cancelled))
            return
        }
        self.isDeviceStarted = true
        self.isStreamingActive = true
        self.pendingStartGate = nil
        self.isStreamingActiveFlag = 1
        OSMemoryBarrier()
        stateLock.unlock()

        AppLogger.shared.info("AudioCaptureProcessTap started successfully (TapID: \(tapID), AggregateID: \(aggregateID))", subsystem: "AudioCaptureProcessTap")
        gate.fire(.success(()))

 //9. Arm Fail-Closed 5-Second Silence Watchdog
        armSilenceWatchdog()
    }

    private func failSetup(gate: ProcessTapStartCompletionGate, error: Error) {
        teardownCoreAudioResources()
        gate.fire(.failure(error))
    }

    private func teardownCoreAudioResources() {
        self.isStreamingActiveFlag = 0
        OSMemoryBarrier()

        let sourceToCancel = self.ingressSignalSource
        self.ingressSignalSource = nil
        sourceToCancel?.cancel()

        stateLock.lock()
        let aggID = self.activeAggregateDeviceID
        let procID = self.activeIOProcID
        let tapID = self.activeTapID
        let wasStarted = self.isDeviceStarted

        self.isDeviceStarted = false
        self.activeIOProcID = nil
        self.activeAggregateDeviceID = 0
        self.activeTapID = 0
        self.isStreamingActive = false
        stateLock.unlock()

 //1. Stop audio device
        if wasStarted, aggID != 0, let proc = procID {
            let stopStatus = AudioDeviceStop(aggID, proc)
            if stopStatus != noErr {
                AppLogger.shared.debug("AudioDeviceStop returned status: \(stopStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

 //2. Destroy IOProc callback
        if aggID != 0, let proc = procID {
            let destroyProcStatus = AudioDeviceDestroyIOProcID(aggID, proc)
            if destroyProcStatus != noErr {
                AppLogger.shared.debug("AudioDeviceDestroyIOProcID returned status: \(destroyProcStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

 //3. Destroy aggregate device
        if aggID != 0 {
            let destroyAggStatus = AudioHardwareDestroyAggregateDevice(aggID)
            if destroyAggStatus != noErr {
                AppLogger.shared.debug("AudioHardwareDestroyAggregateDevice returned status: \(destroyAggStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

 //4. Destroy process tap
        if tapID != 0 {
            let destroyTapStatus = AudioHardwareDestroyProcessTap(tapID)
            if destroyTapStatus != noErr {
                AppLogger.shared.debug("AudioHardwareDestroyProcessTap returned status: \(destroyTapStatus)", subsystem: "AudioCaptureProcessTap")
            }
        }

 //Reset ingress buffer asynchronously on captureQueue after IOProc is destroyed
 //so any in-flight callbacks finish before resetting.
        self.captureQueue.async { [weak self] in
            self?.ingressBuffer.reset()
        }

        AppLogger.shared.debug("AudioCaptureProcessTap resources cleanly torn down in reverse order.", subsystem: "AudioCaptureProcessTap")
    }

 //MARK: - Audio IOProc Data Handling

 ///Real-time Core Audio IOProc callback.
 ///Strictly lock-free, zero-allocation, and non-blocking: copies raw samples into the pre-allocated
 ///ingress ring buffer and signals the captureQueue dispatch source.
    private func handleIOProcData(inInputData: UnsafePointer<AudioBufferList>) {
        OSMemoryBarrier()
        guard isStreamingActiveFlag == 1 else { return }
        guard let signalSource = self.ingressSignalSource else { return }

        let bufferList = inInputData.pointee
        guard bufferList.mNumberBuffers > 0 else { return }

        let buffer = bufferList.mBuffers
        guard let rawPointer = buffer.mData, buffer.mDataByteSize > 0 else { return }

        let sampleCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        guard sampleCount > 0 else { return }

        let floatData = rawPointer.assumingMemoryBound(to: Float.self)
        if ingressBuffer.write(from: floatData, count: sampleCount) {
            signalSource.add(data: 1)
        }
    }

 ///Consumer event handler running asynchronously on captureQueue.
 ///Safely handles downmixing, resampling, silence tracking, and client callbacks off the real-time audio thread.
    private func drainIngressBuffer() {
        let drops = ingressBuffer.readAndResetOverflowCount()
        if drops > 0 {
            AppLogger.shared.warn("Process tap ingress ring buffer overflow: dropped \(drops) audio buffer(s)", subsystem: "AudioCaptureProcessTap")
        }

 //Note: tapFormat is negotiated at aggregate device setup and remains fixed
 //for the lifetime of the process tap session. Its channelCount is constant.
        let channelCount = Int(tapFormat?.channelCount ?? 2)
        let inputSampleRate = tapFormat?.sampleRate ?? 48000.0

        let sampleCount = ingressBuffer.readAvailable(into: &ingressDrainBuffer, channelCount: channelCount)
        guard sampleCount > 0 else { return }

        let frameCount = sampleCount / channelCount
        guard frameCount > 0 else { return }

 //Downmix directly into staging buffer
        if stagingMonoBuffer.count < frameCount {
            stagingMonoBuffer = [Float](repeating: 0.0, count: frameCount)
        }

        if channelCount == 1 {
            for i in 0..<frameCount {
                stagingMonoBuffer[i] = ingressDrainBuffer[i]
            }
        } else if channelCount == 2 {
            for i in 0..<frameCount {
                let left = ingressDrainBuffer[i * 2]
                let right = ingressDrainBuffer[i * 2 + 1]
                stagingMonoBuffer[i] = (left + right) * 0.5
            }
        } else {
            let scale = 1.0 / Float(channelCount)
            for i in 0..<frameCount {
                var sum: Float = 0.0
                for ch in 0..<channelCount {
                    sum += ingressDrainBuffer[i * channelCount + ch]
                }
                stagingMonoBuffer[i] = sum * scale
            }
        }

        let monoSlice = Array(stagingMonoBuffer[0..<frameCount])

 //Resample from hardware rate (e.g. 48kHz / 44.1kHz) to 16,000 Hz mono Float32
        guard let resampled = resampleTo16kHz(monoSamples: monoSlice, inputSampleRate: inputSampleRate) else {
            return
        }

 //Compute RMS and peak audio metering levels
        let (rms, peakVal) = AudioMetering.calculate(resampled)

 //Track non-silent frames and peak amplitude for watchdog diagnostics
        stateLock.lock()
        ioProcCallbackCount += 1
        if peakVal > self.lastPeakAmplitude {
            self.lastPeakAmplitude = peakVal
        }
        if peakVal > 0.0001 || rms > 0.0001 {
            nonSilentFrameCount += resampled.count
        }
        stateLock.unlock()

 //Dispatch callbacks safely on captureQueue
        let levelCallback: (@Sendable (Float, Float) -> Void)?
        let samplesCallback: (@Sendable ([Float]) -> Void)?
        stateLock.lock()
        levelCallback = _onAudioLevel
        samplesCallback = _onSamplesCaptured
        stateLock.unlock()

        levelCallback?(rms, peakVal)
        samplesCallback?(resampled)
    }

 //MARK: - Resampling Helper

    public func resampleTo16kHz(monoSamples: [Float], inputSampleRate: Double) -> [Float]? {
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
            dest.initialize(from: monoSamples, count: monoSamples.count)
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
                outStatus.pointee = .endOfStream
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

 //MARK: - Silence Watchdog

    internal var silenceWatchdogTimeout: TimeInterval = 5.0

    internal func armSilenceWatchdog() {
        let timeout = silenceWatchdogTimeout
        captureQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            guard self.isStreamingActive, !self.silenceWatchdogFired else {
                self.stateLock.unlock()
                return
            }
            let frames = self.nonSilentFrameCount
            let ioCount = self.ioProcCallbackCount
            let peak = self.lastPeakAmplitude
            self.stateLock.unlock()

            if frames == 0 {
                let defaultOutputID = Self.getDefaultOutputDeviceID()
                let devUID = defaultOutputID != nil ? (Self.getDeviceUID(for: defaultOutputID!) ?? "None") : "None"
                let isRunning = self.isOutputRunning()

 //If output device is NOT running (i.e. system audio is currently idle/silent),
 //do NOT fail the session. Keep waiting.
                if !isRunning {
                    AppLogger.shared.info(
                        "AudioCaptureProcessTap: default output device is idle (isRunning: false, dev: [\(devUID)], ioCallbacks: \(ioCount)). Waiting for system audio playback...",
                        subsystem: "AudioCaptureProcessTap"
                    )
                    self.stateLock.lock()
                    let waitingCallback = self._onWaitingForAudio
                    self.stateLock.unlock()
                    waitingCallback?()

 //Re-arm watchdog to check again
                    self.armSilenceWatchdog()
                    return
                }

 //If output device IS running somewhere (or property read failed) but zero frames were captured, fail closed.
                self.stateLock.lock()
                self.silenceWatchdogFired = true
                let errCallback = self._onError
                self.stateLock.unlock()

                AppLogger.shared.error(
                    "AudioCaptureProcessTap \(timeout)s silence watchdog triggered: output is active (isRunning: true, dev: [\(devUID)]) but zero non-silent frames captured (ioCallbacks: \(ioCount), peak: \(peak)). Check Audio Capture permissions.",
                    subsystem: "AudioCaptureProcessTap"
                )
                self.stopStreaming()
                errCallback?(AudioCaptureProcessTapError.silenceDetected)
            }
        }
    }

    internal func setStreamingActiveForTesting(_ active: Bool) {
        stateLock.lock()
        isStreamingActive = active
        if !active {
            silenceWatchdogFired = false
        }
        stateLock.unlock()
    }

 //MARK: - Core Audio Property Helpers

 ///Generic helper to query a Core Audio property.
    public static func readProperty<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        defaultValue: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = defaultValue
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &val)
        guard status == noErr else { return nil }
        return val
    }

 ///Translates a PID to its Core Audio AudioObjectID.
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

 ///Queries the unique identifier string for a Core Audio tap object.
    public static func getTapUID(for tapID: AudioObjectID) -> String? {
        guard let unmanaged: Unmanaged<CFString>? = readProperty(
            objectID: tapID,
            selector: kAudioTapPropertyUID,
            defaultValue: nil
        ), let cf = unmanaged else { return nil }
        return cf.takeRetainedValue() as String
    }

 ///Queries the stream basic description format for a Core Audio tap object.
    public static func getTapFormat(for tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        readProperty(
            objectID: tapID,
            selector: kAudioTapPropertyFormat,
            defaultValue: AudioStreamBasicDescription()
        )
    }

 //MARK: - Core Audio Device Helpers

 ///Queries the default system output device ID.
    public static func getDefaultOutputDeviceID() -> AudioDeviceID? {
        let id: AudioDeviceID? = readProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            defaultValue: 0
        )
        guard let devID = id, devID != 0 else { return nil }
        return devID
    }

 ///Queries the unique identifier string for a Core Audio device.
    public static func getDeviceUID(for deviceID: AudioDeviceID) -> String? {
        guard let unmanaged: Unmanaged<CFString>? = readProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceUID,
            defaultValue: nil
        ), let cf = unmanaged else { return nil }
        return cf.takeRetainedValue() as String
    }

 ///Checks whether audio is currently playing through the device.
 ///Fails closed: if the property read fails, treats as running (true).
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
