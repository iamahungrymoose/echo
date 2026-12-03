import Foundation

///Represents a distinct speaker's speech time range within a recording.
public struct SpeakerSegment: Sendable, Equatable {
 ///Internal speaker identifier, e.g. "SPEAKER_00", "SPEAKER_01" or canonical "Speaker A".
    public let speakerId: String
 ///Start time in seconds relative to the audio buffer.
    public let start: Double
 ///End time in seconds relative to the audio buffer.
    public let end: Double
 ///Acoustic clustering confidence quality score (0.0 to 1.0).
    public let qualityScore: Float
 ///Acoustic or structural diagnostic flags (e.g. "multi_speaker_overlap").
    public let flags: [String]

    public init(
        speakerId: String,
        start: Double,
        end: Double,
        qualityScore: Float = 1.0,
        flags: [String] = []
    ) {
        self.speakerId = speakerId
        self.start = start
        self.end = end
        self.qualityScore = qualityScore
        self.flags = flags
    }

 ///Duration of the speaker segment in seconds.
    public var duration: Double {
        max(0, end - start)
    }
}

///Backplane protocol for speaker diarization engines.
///Enables on-device speaker attribution without coupling Whisper transcription to speaker analysis.
public protocol SpeakerDiarizing: Sendable {
 ///Pre-warms or verifies that the CoreML diarization models are resident in memory.
    func prepare() async throws

 ///Analyzes a 16 kHz mono Float32 audio buffer and returns speaker-attributed segments.
 ///Audio shorter than the 5-second acoustic threshold returns an empty array to trigger turn heuristics.
    func diarize(samples: [Float]) async throws -> [SpeakerSegment]

 ///Evicts loaded CoreML models from memory (for 10-minute idle eviction).
    func unload() async

 ///Whether the diarization engine currently has models resident in memory.
    var isPrepared: Bool { get async }
}
