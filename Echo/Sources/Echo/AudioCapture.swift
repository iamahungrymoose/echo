import Foundation
import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox

public struct AudioInputDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let isDefault: Bool
    
    public init(id: String, name: String, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
    }
}

public enum AudioCaptureError: LocalizedError {
    case permissionDenied
    case invalidInputNode(String)
    case converterFailed(String)
    case engineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone permission is denied or restricted."
        case .invalidInputNode(let details):
            return "Audio input node unavailable: \(details)"
        case .converterFailed(let details):
            return "Audio converter failed: \(details)"
        case .engineFailed(let details):
            return "AVAudioEngine failed: \(details)"
        }
    }
}

///Native macOS audio capture module using AVAudioEngine.
///Records 16kHz mono Float32 PCM directly into RAM, with continuous
///streaming to a crash-resilient rolling disk cache.
public final class AudioCapture: AudioInputSource, @unchecked Sendable {
    private let audioEngine = AVAudioEngine()
    private let targetFormat: AVAudioFormat
    private let bufferLock = NSLock()
    private var inMemorySamples: [Float] = []
    
    private var _isRecording: Bool = false
    private var _isStreaming: Bool = false
    private var _currentDeviceUID: String?
    private var _engineWasTouched: Bool = false

    public var isRecording: Bool {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _isRecording
    }

    public var isStreaming: Bool {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _isStreaming
    }

    public var isRunning: Bool {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _isStreaming || _isRecording
    }

    public var currentDeviceUID: String? {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _currentDeviceUID
    }

    public let mode: AudioInputMode = .microphone
    private let monitorQueue = DispatchQueue(label: "com.projectecho.Echo.AudioCaptureMonitor", qos: .userInitiated)
    private var captureGeneration: UInt64 = 0
    private var configChangeObserver: NSObjectProtocol?
    private var aliveListenerState: (deviceID: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?
    
 ///Real-time audio metering callback: (rms: Float, peak: Float) in [0.0, 1.0]
    public var onAudioLevel: (@Sendable (Float, Float) -> Void)?
    
 ///Real-time raw 16kHz mono Float32 PCM sample tap callback
    public var onSamplesCaptured: (@Sendable ([Float]) -> Void)?

    private var _onError: (@Sendable (Error) -> Void)?

 ///Callback invoked when an unrecoverable audio input error occurs.
    public var onError: (@Sendable (Error) -> Void)? {
        get {
            bufferLock.lock()
            defer { bufferLock.unlock() }
            return _onError
        }
        set {
            bufferLock.lock()
            defer { bufferLock.unlock() }
            _onError = newValue
        }
    }
    
    public var currentHardwareSampleRate: Double {
        return audioEngine.inputNode.outputFormat(forBus: 0).sampleRate
    }

    public var currentHardwareChannels: Int {
        return Int(audioEngine.inputNode.outputFormat(forBus: 0).channelCount)
    }
    
 //Emergency cache file handle
    private var emergencyFileHandle: FileHandle?
    private let emergencyCacheURL: URL

    public init() {
 //whisper.cpp requires strictly 16kHz, 1-channel (mono), 32-bit float PCM
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 16000.0,
                                         channels: 1,
                                         interleaved: false) else {
            fatalError("Could not create target 16kHz Float32 AVAudioFormat")
        }
        self.targetFormat = format

        let cachesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let echoCacheDir = cachesDirectory.appendingPathComponent("ProjectEcho", isDirectory: true)
        try? FileManager.default.createDirectory(at: echoCacheDir, withIntermediateDirectories: true)
        self.emergencyCacheURL = echoCacheDir.appendingPathComponent("emergency_buffer.pcm")
    }

    deinit {
        _ = stopRecording()
    }

 ///Check current microphone permission status under macOS TCC.
    public static func checkMicrophonePermission() -> Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

 ///Requests mic permission asynchronously if not determined.
    public static func requestMicrophonePermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

 ///Opens macOS System Settings directly to Privacy & Security -> Microphone.
 ///Mirrors TextInsertion.openAccessibilitySettings - same deep-link pattern, different
 ///privacy pane. Added for the error banner's "what to fix" suggestion (, 2026-09-26,
 ///), since a denied-microphone error is otherwise a dead end without this.
    public static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

 ///Retrieves the system default input AudioDeviceID from CoreAudio.
    public static func defaultInputDeviceID() -> AudioDeviceID? {
        let devID: AudioDeviceID? = AudioCaptureProcessTap.readProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultInputDevice,
            defaultValue: 0
        )
        guard let id = devID, id != 0, id != kAudioDeviceUnknown else { return nil }
        return id
    }

 ///Retrieves the system default input device UID from CoreAudio, falling back to AVCaptureDevice.
    public static func defaultInputDeviceUID() -> String? {
        if let id = defaultInputDeviceID(), let uid = AudioCaptureProcessTap.getDeviceUID(for: id) {
            return uid
        }
        return AVCaptureDevice.default(for: .audio)?.uniqueID
    }

 ///Pure check for Core Audio Bluetooth transport constants.
    internal static func isBluetoothTransportType(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

 ///Returns true when the specified input device (or system default input device when nil/"default") uses Bluetooth transport.
    public static func isBluetoothInputDevice(uid: String?) -> Bool {
        let resolvedID: AudioDeviceID?
        if let uid = uid, !uid.isEmpty, uid != "default" {
            resolvedID = audioDeviceID(from: uid)
        } else {
            resolvedID = defaultInputDeviceID()
        }
        guard let devID = resolvedID, devID != 0, devID != kAudioDeviceUnknown else {
            return false
        }
        guard let transport: UInt32 = AudioCaptureProcessTap.readProperty(
            objectID: devID,
            selector: kAudioDevicePropertyTransportType,
            defaultValue: 0
        ) else {
            return false
        }
        return isBluetoothTransportType(transport)
    }

    private static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0, deviceID != kAudioDeviceUnknown else { return false }
        guard let alive: UInt32 = AudioCaptureProcessTap.readProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            defaultValue: 0
        ) else {
            return false
        }
        return alive != 0
    }

 ///Enumerates all currently connected audio input devices, ensuring the system default device is first.
    public static func availableInputDevices() -> [AudioInputDevice] {
        var devices: [AudioInputDevice] = []
        let defaultUID = defaultInputDeviceUID()
        
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        for d in discovery.devices {
            let isDef = (d.uniqueID == defaultUID)
            devices.append(AudioInputDevice(id: d.uniqueID, name: d.localizedName, isDefault: isDef))
        }
        
        if !devices.isEmpty && !devices.contains(where: { $0.isDefault }) {
            let first = devices[0]
            devices[0] = AudioInputDevice(id: first.id, name: first.name, isDefault: true)
        }
        
 //Sort so the default device is always first, followed by remaining devices alphabetically
        devices.sort { a, b in
            if a.isDefault != b.isDefault {
                return a.isDefault && !b.isDefault
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        
        if devices.isEmpty {
            devices.append(AudioInputDevice(id: "default", name: "System Default Microphone", isDefault: true))
        }
        return devices
    }

 ///Targets a specific audio input device by UID. Passing nil or "default" resets to system default.
    public func setInputDevice(uid: String?) {
 //AudioUnitSetProperty(kAudioOutputUnitProperty_CurrentDevice)
 //on a running AUHAL is unsafe while a tap is installed and the engine is actively
 //rendering - Apple's own guidance is to stop the engine before changing the device.
 //Nothing upstream (AppState.selectMicrophone) was gating this against mid-recording
 //calls, so a device switch during an in-progress recording could corrupt the tap or
 //crash the process. Guarding here (the engine layer) protects every caller, not just
 //the current UI path.
        bufferLock.lock()
        let captureInProgress = _isRecording || _isStreaming
        bufferLock.unlock()
        guard !captureInProgress else {
            AppLogger.shared.warn("Ignored setInputDevice(\(uid ?? "nil")): cannot switch microphone while capture is in progress.", subsystem: "AudioCapture")
            return
        }
        
        guard let uid = uid, !uid.isEmpty, uid != "default" else {
            bufferLock.lock()
            let hadCustomUID = (_currentDeviceUID != nil)
            _currentDeviceUID = nil
            bufferLock.unlock()
            if hadCustomUID,
               let defID = AudioCapture.defaultInputDeviceID(),
               let audioUnit = audioEngine.inputNode.audioUnit {
                bufferLock.lock()
                _engineWasTouched = true
                bufferLock.unlock()
                var targetID = defID
                _ = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &targetID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
            }
            return
        }
        if let devID = AudioCapture.audioDeviceID(from: uid),
           let audioUnit = audioEngine.inputNode.audioUnit {
            bufferLock.lock()
            _engineWasTouched = true
            bufferLock.unlock()
            var targetID = devID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &targetID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status == noErr {
                bufferLock.lock()
                _currentDeviceUID = uid
                bufferLock.unlock()
                AppLogger.shared.info("Set audio input device to \(uid) (ID: \(devID))", subsystem: "AudioCapture")
            } else {
                AppLogger.shared.warn("Failed to set audio input device \(uid): OSStatus \(status)", subsystem: "AudioCapture")
            }
        }
    }

    private static func audioDeviceID(from uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDeviceForUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioDeviceUnknown
        var cfUID = uid as CFString
        var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            withUnsafeMutablePointer(to: &deviceID) { devPtr in
                var translation = AudioValueTranslation(
                    mInputData: uidPtr,
                    mInputDataSize: UInt32(MemoryLayout<CFString>.size),
                    mOutputData: devPtr,
                    mOutputDataSize: UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &translation)
            }
        }
        return status == noErr && deviceID != kAudioDeviceUnknown ? deviceID : nil
    }

 ///Installs the format-adaptive input tap on bus 0.
    private func installInputTap() {
        let inputNode = audioEngine.inputNode
        inputNode.removeTap(onBus: 0)

 //Install audio tap on input node bus 0 using the native bus format (format: nil)
 //to prevent NSException on macOS when hardware sample rates switch or differ from default bus format.
        var activeConverter: AVAudioConverter?
        var lastFormat: AVAudioFormat?

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] (incomingBuffer, _) in
            guard let self = self else { return }
            let inFormat = incomingBuffer.format
            guard inFormat.sampleRate > 0 && inFormat.channelCount > 0 else { return }

            if activeConverter == nil || lastFormat != inFormat {
                activeConverter = AVAudioConverter(from: inFormat, to: self.targetFormat)
                lastFormat = inFormat
            }
            guard let converter = activeConverter else { return }
            self.processIncomingBuffer(incomingBuffer, converter: converter)
        }
    }

 ///Starts recording audio into RAM.
    public func startRecording() throws {
        removeCaptureMonitors()

        bufferLock.lock()
        if _isRecording {
            bufferLock.unlock()
            return
        }

 //Clear in-memory buffer
        inMemorySamples.removeAll(keepingCapacity: true)

 //Initialize emergency rolling buffer on disk only for non-streaming recordings
        if !_isStreaming {
            if FileManager.default.fileExists(atPath: emergencyCacheURL.path) {
                try? FileManager.default.removeItem(at: emergencyCacheURL)
            }
 //Security: this file holds raw dictated audio, so it must not be created with the
 //default (umask-derived, typically world-readable) permissions. Restrict it to the
 //owner only (0600) at creation time, matching the "100% private" promise in the spec.
            let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            FileManager.default.createFile(atPath: emergencyCacheURL.path, contents: nil, attributes: ownerOnly)
            emergencyFileHandle = try? FileHandle(forWritingTo: emergencyCacheURL)
        }

        _engineWasTouched = true
        installInputTap()

        let activeGeneration: UInt64
        let selectedUID = _currentDeviceUID
        do {
            audioEngine.prepare()
            try audioEngine.start()
            _isRecording = true
            captureGeneration &+= 1
            activeGeneration = captureGeneration
            bufferLock.unlock()
        } catch {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            audioEngine.reset()
            emergencyFileHandle?.closeFile()
            emergencyFileHandle = nil
            _isStreaming = false
            bufferLock.unlock()
            throw AudioCaptureError.engineFailed(error.localizedDescription)
        }

        installCaptureMonitors(generation: activeGeneration, selectedUID: selectedUID)
    }

 ///Starts audio capture in continuous streaming mode (no unbounded in-memory accumulation).
 ///Microphone start via AVAudioEngine is fast and synchronous, so `completion` fires
 ///before this call returns - unlike AudioCaptureProcessTap's async setup,
 ///which completes asynchronously. Conforms to the completion-based AudioInputSource
 ///protocol adopted for the non-blocking-start fix.
    public func startStreaming(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        bufferLock.lock()
        _isStreaming = true
        bufferLock.unlock()
        do {
            try startRecording()
            completion(.success(()))
        } catch {
            bufferLock.lock()
            _isStreaming = false
            bufferLock.unlock()
            completion(.failure(error))
        }
    }

 ///Stops recording and returns the accumulated 16kHz mono Float32 samples in RAM.
    public func stopRecording() -> [Float] {
        bufferLock.lock()
        guard _isRecording else {
            _isStreaming = false
            let samples = inMemorySamples
            let staleObs = configChangeObserver
            configChangeObserver = nil
            let staleAlive = aliveListenerState
            aliveListenerState = nil
            bufferLock.unlock()
            unregisterMonitors(configObserver: staleObs, aliveListener: staleAlive)
            return samples
        }

        _isRecording = false
        let wasStreaming = _isStreaming
        _isStreaming = false
        let shouldTeardownEngine = _engineWasTouched
        _engineWasTouched = false
        captureGeneration &+= 1
        let samples = inMemorySamples
        let handle = emergencyFileHandle
        emergencyFileHandle = nil
        let obs = configChangeObserver
        configChangeObserver = nil
        let alive = aliveListenerState
        aliveListenerState = nil
        bufferLock.unlock()

        unregisterMonitors(configObserver: obs, aliveListener: alive)

 //Safely tear down audio tap and reset engine outside bufferLock so CoreAudio callbacks never deadlock
        if shouldTeardownEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            audioEngine.reset()
        }

        if !wasStreaming {
            handle?.synchronizeFile()
            handle?.closeFile()
        }

        return samples
    }

    private func installCaptureMonitors(generation: UInt64, selectedUID: String?) {
        let monitoredID: AudioDeviceID?
        if let uid = selectedUID, !uid.isEmpty, uid != "default" {
            monitoredID = Self.audioDeviceID(from: uid)
        } else {
            monitoredID = Self.defaultInputDeviceID()
        }

        let obs = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChangeNotification(generation: generation, monitoredDeviceID: monitoredID)
        }

        var installedAlive: (deviceID: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?
        if let devID = monitoredID, devID != 0, devID != kAudioDeviceUnknown {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleDeviceAlivePropertyChanged(generation: generation, deviceID: devID)
            }
            let status = AudioObjectAddPropertyListenerBlock(devID, &address, monitorQueue, block)
            if status == noErr {
                installedAlive = (devID, block)
            }
        }

        bufferLock.lock()
        guard _isRecording && captureGeneration == generation else {
            bufferLock.unlock()
            unregisterMonitors(configObserver: obs, aliveListener: installedAlive)
            return
        }
        let previousObs = configChangeObserver
        let previousAlive = aliveListenerState
        configChangeObserver = obs
        aliveListenerState = installedAlive
        bufferLock.unlock()

        unregisterMonitors(configObserver: previousObs, aliveListener: previousAlive)
    }

    private func removeCaptureMonitors() {
        bufferLock.lock()
        let obs = configChangeObserver
        configChangeObserver = nil
        let alive = aliveListenerState
        aliveListenerState = nil
        bufferLock.unlock()
        unregisterMonitors(configObserver: obs, aliveListener: alive)
    }

    private func unregisterMonitors(
        configObserver: NSObjectProtocol?,
        aliveListener: (deviceID: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?
    ) {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let alive = aliveListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(alive.deviceID, &address, monitorQueue, alive.block)
        }
    }

    private func handleDeviceAlivePropertyChanged(generation: UInt64, deviceID: AudioDeviceID) {
        if !Self.isDeviceAlive(deviceID) {
            AppLogger.shared.warn("Active microphone device (ID: \(deviceID)) reported not alive.", subsystem: "AudioCapture")
            failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
        }
    }

    private func handleConfigurationChangeNotification(generation: UInt64, monitoredDeviceID: AudioDeviceID?) {
        monitorQueue.async { [weak self] in
            guard let self = self else { return }

            self.bufferLock.lock()
            let stillActive = self._isRecording && self.captureGeneration == generation
            let selectedUID = self._currentDeviceUID
            self.bufferLock.unlock()
            guard stillActive else { return }

            if let uid = selectedUID, !uid.isEmpty, uid != "default" {
                guard let devID = Self.audioDeviceID(from: uid), Self.isDeviceAlive(devID) else {
                    self.failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
                    return
                }
            } else if let monitoredID = monitoredDeviceID, !Self.isDeviceAlive(monitoredID) {
                self.failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
                return
            } else if Self.defaultInputDeviceID() == nil {
                self.failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
                return
            }

            self.bufferLock.lock()
            guard self._isRecording && self.captureGeneration == generation else {
                self.bufferLock.unlock()
                return
            }

            let hwFormat = self.audioEngine.inputNode.inputFormat(forBus: 0)
            guard hwFormat.channelCount > 0 && hwFormat.sampleRate > 0 else {
                self.bufferLock.unlock()
                self.failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
                return
            }

            if !self.audioEngine.isRunning {
                self.installInputTap()
                self.audioEngine.prepare()
                do {
                    try self.audioEngine.start()
                } catch {
                    self.bufferLock.unlock()
                    self.failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
                    return
                }
                if !self.audioEngine.isRunning {
                    self.bufferLock.unlock()
                    self.failActiveCapture(generation: generation, reason: "Microphone disconnected or audio configuration changed.")
                    return
                }
            }
            self.bufferLock.unlock()
        }
    }

    private func failActiveCapture(generation: UInt64?, reason: String, touchEngine: Bool = true) {
        bufferLock.lock()
        guard _isRecording else {
            bufferLock.unlock()
            return
        }
        if let gen = generation, captureGeneration != gen {
            bufferLock.unlock()
            return
        }

        _isRecording = false
        let wasStreaming = _isStreaming
        _isStreaming = false
        let shouldTeardownEngine = touchEngine && _engineWasTouched
        if shouldTeardownEngine {
            _engineWasTouched = false
        }
        captureGeneration &+= 1
        let handle = emergencyFileHandle
        emergencyFileHandle = nil
        let obs = configChangeObserver
        configChangeObserver = nil
        let alive = aliveListenerState
        aliveListenerState = nil
        let errCallback = _onError
        bufferLock.unlock()

        unregisterMonitors(configObserver: obs, aliveListener: alive)

        if shouldTeardownEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            audioEngine.reset()
        }

        if !wasStreaming {
            handle?.synchronizeFile()
            handle?.closeFile()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            errCallback?(AudioCaptureError.engineFailed(reason))
        }
    }

 //MARK: - Internal Testing Seams

 ///Sets internal recording/streaming state without touching AVAudioEngine or CoreAudio HAL for hermetic tests.
    internal func setStreamingStateForTesting(_ active: Bool, deviceUID: String? = nil) {
        bufferLock.lock()
        _isRecording = active
        _isStreaming = active
        if let deviceUID = deviceUID {
            _currentDeviceUID = deviceUID
        }
        captureGeneration &+= 1
        bufferLock.unlock()
    }

 ///Simulates an unrecoverable microphone disconnect or engine configuration failure for hermetic tests.
    internal func simulateDeviceLossForTesting(reason: String = "Microphone disconnected or audio configuration changed.") {
        failActiveCapture(generation: nil, reason: reason, touchEngine: false)
    }

 ///Installs only the `.AVAudioEngineConfigurationChange` notification observer (without touching Core Audio HAL)
 ///and posts a notification on `audioEngine` so unit tests can verify config-change failure delivery and
 ///observer cleanup on `stopRecording()`.
    internal func installConfigChangeObserverForTesting(selectedUID: String? = "NonExistentMockUID") {
        bufferLock.lock()
        let gen = captureGeneration
        _currentDeviceUID = selectedUID
        bufferLock.unlock()

        let obs = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChangeNotification(generation: gen, monitoredDeviceID: nil)
        }

        bufferLock.lock()
        let prev = configChangeObserver
        configChangeObserver = obs
        bufferLock.unlock()
        unregisterMonitors(configObserver: prev, aliveListener: nil)
    }

    internal func postConfigChangeNotificationForTesting() {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: audioEngine)
    }

    internal var hasConfigChangeObserverForTesting: Bool {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return configChangeObserver != nil
    }

 ///Stops audio capture in streaming mode per AudioInputSource protocol.
    public func stopStreaming() {
        _ = stopRecording()
    }

 ///Processes an incoming audio buffer, converting it to 16kHz mono and appending to RAM and disk cache.
    private func processIncomingBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let sampleRateRatio = 16000.0 / buffer.format.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(buffer.frameLength) * sampleRateRatio) + 512

        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return
        }

        var isConsumed = false
        var conversionError: NSError?

        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if isConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            isConsumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        let status = converter.convert(to: outputBuffer, error: &conversionError, withInputFrom: inputBlock)

        if status == .haveData || status == .inputRanDry {
            let frameLength = Int(outputBuffer.frameLength)
            guard frameLength > 0, let channelData = outputBuffer.floatChannelData?[0] else { return }

            let newSamples = Array(UnsafeBufferPointer(start: channelData, count: frameLength))

            bufferLock.lock()
            guard _isRecording else {
                bufferLock.unlock()
                return
            }
            let streaming = _isStreaming
            if !streaming {
                inMemorySamples.append(contentsOf: newSamples)
                
 //Continuous rolling write to disk cache
                newSamples.withUnsafeBytes { rawBuffer in
                    emergencyFileHandle?.write(Data(rawBuffer))
                }
            }
            let tapCallback = onSamplesCaptured
            let levelCallback = onAudioLevel
            bufferLock.unlock()

 //Forward samples to streaming tap
            tapCallback?(newSamples)

 //Calculate RMS and Peak for live UI metering
            let (rms, peak) = AudioMetering.calculate(newSamples)
            let clampedPeak = min(max(peak, 0.0), 1.0)
            levelCallback?(rms, clampedPeak)
        }
    }

 ///Reads any un-transcribed emergency buffer recovered from disk on crash/reboot.
    public static func recoverEmergencyBuffer() -> [Float]? {
        let cachesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let emergencyCacheURL = cachesDirectory.appendingPathComponent("ProjectEcho/emergency_buffer.pcm")
        guard let data = try? Data(contentsOf: emergencyCacheURL), !data.isEmpty else {
            return nil
        }
        let sampleCount = data.count / MemoryLayout<Float>.size
        var samples = [Float](repeating: 0.0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

 ///Clears the emergency rolling buffer.
    public static func clearEmergencyBuffer() {
        let cachesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let emergencyCacheURL = cachesDirectory.appendingPathComponent("ProjectEcho/emergency_buffer.pcm")
        try? FileManager.default.removeItem(at: emergencyCacheURL)
    }

 ///Computes audio statistics (duration, RMS amplitude, peak amplitude) for diagnostics.
    public static func computeAudioStatistics(_ samples: [Float]) -> (duration: Double, rms: Float, peak: Float) {
        guard !samples.isEmpty else { return (0.0, 0.0, 0.0) }
        let duration = Double(samples.count) / 16000.0
        let (rms, maxPeak) = AudioMetering.calculate(samples)
        return (duration, rms, maxPeak)
    }
}
