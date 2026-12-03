import Foundation
import CoreML
import FluidAudio

///Native speaker diarization engine leveraging FluidAudio.
///Backed by NVIDIA Nemotron 3 Diarization (FastConformer with cross-attention speaker caching)
///running directly on Apple Silicon via CoreML.
public actor SpeakerDiarizer: SpeakerDiarizing {
    private var nemotronModels: Nemotron3Models?
    private var nemotronDiarizer: Nemotron3Diarizer?
    private let modelsDirectory: URL?
    private let minimumSampleCount: Int
    private let nemotronConfig: Nemotron3Config

 ///Default sample rate expected by the diarization pipeline (16 kHz mono).
    public static let targetSampleRate: Int = 16_000

 ///Minimum audio duration required for reliable acoustic speaker clustering (5 seconds).
    public static let minimumDurationSeconds: Double = 5.0

    public init(modelsDirectory: URL? = nil, config: Nemotron3Config = .offline) {
        self.modelsDirectory = modelsDirectory
        self.minimumSampleCount = Int(Self.minimumDurationSeconds * Double(Self.targetSampleRate))
        self.nemotronConfig = config
    }

 ///Whether the diarization engine currently has models loaded in memory.
    public var isPrepared: Bool {
        nemotronModels != nil
    }

 ///Pre-warms or prepares the CoreML diarization models from local directory.
    public func prepare() async throws {
        if nemotronModels != nil {
            return
        }

        let loadedModels: Nemotron3Models
        let sourceDescription: String
        if let modelsDir = try? Nemotron3ModelSeeder.prepareModelsDirectory(
            customDirectory: modelsDirectory,
            config: nemotronConfig
        ) {
            let flatModelURL = modelsDir.appendingPathComponent(nemotronConfig.modelFileName)
            if FileManager.default.fileExists(atPath: flatModelURL.path) {
                loadedModels = try await Nemotron3Models.load(config: nemotronConfig, directory: modelsDir)
            } else {
                loadedModels = try await Nemotron3Models.loadFromHuggingFace(config: nemotronConfig)
            }
            sourceDescription = modelsDir.path
        } else if modelsDirectory == nil && Nemotron3ModelSeeder.bundledDirectory == nil {
            loadedModels = try await Nemotron3Models.loadFromHuggingFace(config: nemotronConfig)
            sourceDescription = Nemotron3ModelSeeder.fluidAudioCacheDirectory.path
        } else {
 //Re-run to throw the specific fail-closed error for corrupt custom/bundled assets
            let modelsDir = try Nemotron3ModelSeeder.prepareModelsDirectory(
                customDirectory: modelsDirectory,
                config: nemotronConfig
            )
            loadedModels = try await Nemotron3Models.load(config: nemotronConfig, directory: modelsDir)
            sourceDescription = modelsDir.path
        }
        self.nemotronModels = loadedModels
        self.nemotronDiarizer = Nemotron3Diarizer(config: nemotronConfig, models: loadedModels)
        AppLogger.shared.info(
            "SpeakerDiarizer (Nemotron 3) models prepared successfully on Apple Silicon from \(sourceDescription)",
            subsystem: "Diarization"
        )
    }

 ///Diarizes 16 kHz mono Float32 audio samples into speaker-attributed intervals.
 ///Audio shorter than 5 seconds returns an empty array to trigger turn-taking fallback heuristics.
    public func diarize(samples: [Float]) async throws -> [SpeakerSegment] {
        guard samples.count >= minimumSampleCount else {
            AppLogger.shared.debug(
                "Audio duration (\(Double(samples.count) / Double(Self.targetSampleRate))s) is below 5s threshold; skipping acoustic clustering for fallback turn heuristics",
                subsystem: "Diarization"
            )
            return []
        }

        if nemotronDiarizer == nil {
            try await prepare()
        }

        guard let diarizer = nemotronDiarizer else {
            throw Nemotron3Error.invalidState("Nemotron3Diarizer not initialized")
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let (probs, frameCount) = try diarizer.processComplete(samples)
        let numSpeakers = nemotronConfig.numSpeakers
        let nemoSegments = Nemotron3Diarizer.segments(
            probabilities: probs,
            frameCount: frameCount,
            numSpeakers: numSpeakers,
            threshold: 0.5,
            frameSeconds: 0.01,
            minDurationSeconds: 0.2
        )
        let duration = CFAbsoluteTimeGetCurrent() - startTime

        let segments = nemoSegments.map { seg -> SpeakerSegment in
            let startFrame = max(0, min(frameCount, Int(round(Double(seg.startSeconds) / 0.01))))
            let endFrame = max(startFrame, min(frameCount, Int(round(Double(seg.endSeconds) / 0.01))))
            let frameCountInSeg = endFrame - startFrame

            var quality: Float = 1.0
            var segmentFlags: [String] = []

            if frameCountInSeg > 0 {
                var sumProb: Float = 0.0
                var hasOverlap = false

                for f in startFrame..<endFrame {
                    let baseIdx = f * numSpeakers
                    sumProb += probs[baseIdx + seg.speakerIndex]

                    for otherSpk in 0..<numSpeakers {
                        if otherSpk != seg.speakerIndex && probs[baseIdx + otherSpk] > 0.5 {
                            hasOverlap = true
                        }
                    }
                }

                let meanPosterior = sumProb / Float(frameCountInSeg)
                quality = min(1.0, max(0.0, meanPosterior))
                if hasOverlap {
                    segmentFlags.append("multi_speaker_overlap")
                }
            }

            return SpeakerSegment(
                speakerId: "Speaker \(seg.speakerIndex)",
                start: Double(seg.startSeconds),
                end: Double(seg.endSeconds),
                qualityScore: quality,
                flags: segmentFlags
            )
        }

        AppLogger.shared.info(
            "Diarization (Nemotron 3) completed in \(String(format: "%.2f", duration))s: detected \(segments.count) segments across \(Set(segments.map(\.speakerId)).count) speaker(s)",
            subsystem: "Diarization"
        )

        return segments
    }

 ///Evicts CoreML models from unified memory. Called after 10 minutes of inactivity.
    public func unload() {
        if nemotronModels != nil {
            nemotronModels = nil
            nemotronDiarizer = nil
            AppLogger.shared.info("SpeakerDiarizer (Nemotron 3) evicted models from memory (idle policy)", subsystem: "Diarization")
        }
    }
}

