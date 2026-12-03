import Foundation

///Audio input mode selection for live dictation and continuous meeting streaming.
public enum AudioInputMode: String, Codable, CaseIterable, Sendable {
    case microphone = "microphone"
    case systemAudio = "systemAudio"

    public var displayName: String {
        switch self {
        case .microphone:
            return "Microphone"
        case .systemAudio:
            return "System Audio"
        }
    }

    public var label: String {
        displayName
    }

    public var shortLabel: String {
        switch self {
        case .microphone:
            return "Mic"
        case .systemAudio:
            return "System"
        }
    }

    public var iconName: String {
        switch self {
        case .microphone:
            return "mic.fill"
        case .systemAudio:
            return "speaker.wave.2.fill"
        }
    }
}

///Unified abstraction for audio capture input sources (Microphone via AVAudioEngine,
///System Audio Loopback via a Core Audio process tap, or mock test injectors).
public protocol AudioInputSource: AnyObject, Sendable {
 ///Indicates whether the audio source is currently active and delivering samples.
    var isRunning: Bool { get }

 ///Callback invoked with real-time 16,000 Hz mono Float32 PCM samples in [-1.0, 1.0].
    var onSamplesCaptured: (@Sendable ([Float]) -> Void)? { get set }

 ///Callback invoked with audio metering energy levels: (rms: Float, peak: Float) in [0.0, 1.0].
    var onAudioLevel: (@Sendable (Float, Float) -> Void)? { get set }

 ///Callback invoked when an unrecoverable asynchronous error occurs during capture (e.g. silence watchdog, device disconnect).
    var onError: (@Sendable (Error) -> Void)? { get set }

 ///Optional callback invoked when the capture source is waiting for system audio playback.
    var onWaitingForAudio: (@Sendable () -> Void)? { get set }

 ///The input mode category represented by this source.
    var mode: AudioInputMode { get }

 ///Starts audio capture in continuous streaming mode. Non-blocking: implementations
 ///must return promptly and report completion via `completion`, which may fire on any
 ///thread/queue - see AudioCaptureProcessTap for the async process-tap start and
 ///AudioCapture for the trivial synchronous-fire case.
    func startStreaming(completion: @escaping @Sendable (Result<Void, Error>) -> Void)

 ///Stops audio capture and tears down active hardware or screen capture streams.
    func stopStreaming()
}

public extension AudioInputSource {
    var onWaitingForAudio: (@Sendable () -> Void)? {
        get { nil }
        set {}
    }
}

//MARK: - Audio Input Source Factory
///Factory responsible for instantiating the appropriate AudioInputSource implementation.
public enum AudioInputSourceFactory {
 ///Creates the system audio capture source via Core Audio Process Tap.
    public static func makeSystemAudioSource() -> any AudioInputSource {
        AudioCaptureProcessTap()
    }
}
