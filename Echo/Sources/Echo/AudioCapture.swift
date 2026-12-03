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
    
    private(set) public var isRecording: Bool = false
    private(set) public var isStreaming: Bool = false
    public var isRunning: Bool { isStreaming || isRecording }
    public private(set) var currentDeviceUID: String?
    public let mode: AudioInputMode = .microphone
    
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

 ///Retrieves the system default input device UID from CoreAudio, falling back to AVCaptureDevice.
    public static func defaultInputDeviceUID() -> String? {
        let devID: AudioDeviceID? = AudioCaptureProcessTap.readProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultInputDevice,
            defaultValue: 0
        )
        if let id = devID, id != 0, let uid = AudioCaptureProcessTap.getDeviceUID(for: id) {
            return uid
        }
        return AVCaptureDevice.default(for: .audio)?.uniqueID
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
        let recordingInProgress = isRecording
        bufferLock.unlock()
        guard !recordingInProgress else {
            AppLogger.shared.warn("Ignored setInputDevice(\(uid ?? "nil")): cannot switch microphone while recording is in progress.", subsystem: "AudioCapture")
            return
        }
        
        guard let uid = uid, !uid.isEmpty, uid != "default" else {
            self.currentDeviceUID = nil
            return
        }
        if let devID = AudioCapture.audioDeviceID(from: uid),
           let audioUnit = audioEngine.inputNode.audioUnit {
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
                self.currentDeviceUID = uid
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

 ///Starts recording audio into RAM.
    public func startRecording() throws {
        bufferLock.lock()
        defer { bufferLock.unlock() }

        guard !isRecording else { return }

 //Clear in-memory buffer
        inMemorySamples.removeAll(keepingCapacity: true)

 //Initialize emergency rolling buffer on disk only for non-streaming recordings
        if !isStreaming {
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

        do {
            audioEngine.prepare()
            try audioEngine.start()
            isRecording = true
        } catch {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            audioEngine.reset()
            emergencyFileHandle?.closeFile()
            emergencyFileHandle = nil
            isStreaming = false
            throw AudioCaptureError.engineFailed(error.localizedDescription)
        }
    }

 ///Starts audio capture in continuous streaming mode (no unbounded in-memory accumulation).
 ///Microphone start via AVAudioEngine is fast and synchronous, so `completion` fires
 ///before this call returns - unlike AudioCaptureProcessTap's async setup,
 ///which completes asynchronously. Conforms to the completion-based AudioInputSource
 ///protocol adopted for the non-blocking-start fix.
    public func startStreaming(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        bufferLock.lock()
        isStreaming = true
        bufferLock.unlock()
        do {
            try startRecording()
            completion(.success(()))
        } catch {
            bufferLock.lock()
            isStreaming = false
            bufferLock.unlock()
            completion(.failure(error))
        }
    }

 ///Stops recording and returns the accumulated 16kHz mono Float32 samples in RAM.
    public func stopRecording() -> [Float] {
        bufferLock.lock()
        guard isRecording else {
            let samples = inMemorySamples
            bufferLock.unlock()
            return samples
        }

        isRecording = false
        let wasStreaming = isStreaming
        isStreaming = false
        let samples = inMemorySamples
        let handle = emergencyFileHandle
        emergencyFileHandle = nil
        bufferLock.unlock()

 //Safely tear down audio tap and reset engine outside bufferLock so CoreAudio callbacks never deadlock
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        audioEngine.reset()

        if !wasStreaming {
            handle?.synchronizeFile()
            handle?.closeFile()
        }

        return samples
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
            guard isRecording else {
                bufferLock.unlock()
                return
            }
            let streaming = isStreaming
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
