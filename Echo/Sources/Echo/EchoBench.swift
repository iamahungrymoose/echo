import Foundation
import os
import Darwin
import AVFoundation

//MARK: - Benchmark Errors
public enum EchoBenchError: LocalizedError {
    case fixtureNotFound(String)
    case fixtureReadFailed(String)
    case modelNotFound(String)
    case engineInitializationFailed

    public var errorDescription: String? {
        switch self {
        case .fixtureNotFound(let path):
            return "Benchmark fixture audio file not found at '\(path)'."
        case .fixtureReadFailed(let reason):
            return "Failed to decode benchmark fixture audio: \(reason)"
        case .modelNotFound(let path):
            return "Model weights file not found at '\(path)'."
        case .engineInitializationFailed:
            return "Failed to initialize WhisperEngine for benchmark."
        }
    }
}

//MARK: - Whisper Text Normalizer
///Normalizes reference and hypothesis text for objective Speech-to-Text accuracy comparison.
public enum WhisperTextNormalizer {
    private static let punctuationCharacters = CharacterSet.punctuationCharacters
        .union(CharacterSet.symbols)
        .subtracting(CharacterSet(charactersIn: "-'"))

 ///Normalizes transcript text: lowercases, strips non-essential punctuation, and collapses whitespace.
    public static func normalize(_ text: String) -> String {
        let lower = text.lowercased()
        let cleaned = lower.components(separatedBy: punctuationCharacters).joined(separator: " ")
        let tokens = cleaned.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        return tokens.joined(separator: " ")
    }
}

//MARK: - Benchmark Metrics Calculator
public enum EchoBenchMetrics {
 ///Computes Word Error Rate (WER) using Levenshtein distance on normalized word tokens.
    public static func computeWER(reference: String, hypothesis: String) -> Double {
        let normRef = WhisperTextNormalizer.normalize(reference)
        let normHyp = WhisperTextNormalizer.normalize(hypothesis)

        let refWords = normRef.split(separator: " ").map(String.init)
        let hypWords = normHyp.split(separator: " ").map(String.init)

        if refWords.isEmpty {
            return hypWords.isEmpty ? 0.0 : 1.0
        }
        if hypWords.isEmpty {
            return 1.0
        }

        let n = refWords.count
        let m = hypWords.count

        var d = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = i }
        for j in 0...m { d[0][j] = j }

        for i in 1...n {
            for j in 1...m {
                let cost = (refWords[i - 1] == hypWords[j - 1]) ? 0 : 1
                d[i][j] = min(
                    d[i - 1][j] + 1,        // deletion
                    d[i][j - 1] + 1,        // insertion
                    d[i - 1][j - 1] + cost  // substitution
                )
            }
        }

        let editDistance = Double(d[n][m])
        return editDistance / Double(n)
    }

 ///Evaluates domain jargon recall against target vocabulary terms.
    public static func computeJargonRecall(hypothesis: String, terms: [String]) -> (found: Int, total: Int, recall: Double, missing: [String]) {
        guard !terms.isEmpty else { return (0, 0, 1.0, []) }
        let normHyp = " " + WhisperTextNormalizer.normalize(hypothesis) + " "

        var foundCount = 0
        var missingTerms: [String] = []

        for term in terms {
            let normTerm = WhisperTextNormalizer.normalize(term)
            if !normTerm.isEmpty && normHyp.contains(" " + normTerm + " ") {
                foundCount += 1
            } else {
                missingTerms.append(term)
            }
        }

        let recall = Double(foundCount) / Double(terms.count)
        return (foundCount, terms.count, recall, missingTerms)
    }

 ///Queries Darwin mach task info for peak resident set size in bytes.
    public static func getPeakRSSBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / 4)
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return info.resident_size
    }
}

//MARK: - Benchmark Options & Result Models
public struct EchoBenchOptions: Sendable {
    public var modelPath: String
    public var useCoreML: Bool
    public var runs: Int
    public var duration: Double
    public var initialPrompt: String
    public var jargonTerms: [String]
    public var fixtureAudioURL: URL?
    public var referenceTranscript: String?
    public var chunked: Bool
    public var chunkSizeSeconds: Double

    public static let standardJargonTerms = [
        "Obsidian", "Zettelkasten", "Metal", "Core Audio", "Apple Silicon",
        "Neural Engine", "Kubernetes", "CoreML", "Spectrogram", "Whisper"
    ]

    public init(
        modelPath: String,
        useCoreML: Bool = true,
        runs: Int = 3,
        duration: Double = 5.0,
        initialPrompt: String = "Obsidian, Zettelkasten, Metal, Core Audio, Neural Engine",
        jargonTerms: [String] = EchoBenchOptions.standardJargonTerms,
        fixtureAudioURL: URL? = nil,
        referenceTranscript: String? = nil,
        chunked: Bool = false,
        chunkSizeSeconds: Double = 2.0
    ) {
        self.modelPath = modelPath
        self.useCoreML = useCoreML
        self.runs = max(1, runs)
        self.duration = duration
        self.initialPrompt = initialPrompt
        self.jargonTerms = jargonTerms
        self.fixtureAudioURL = fixtureAudioURL
        self.referenceTranscript = referenceTranscript
        self.chunked = chunked
        self.chunkSizeSeconds = max(0.5, chunkSizeSeconds)
    }
}

public struct EchoBenchResult: Sendable {
    public let modelPath: String
    public let useCoreMLRequested: Bool
    public let isCoreMLActive: Bool
    public let coldLoadSeconds: Double
    public let warmRunElapsedTimes: [Double]
    public let averageRunSeconds: Double
    public let audioDurationSeconds: Double
    public let averageRTF: Double
    public let peakRSSBytes: UInt64
    public let jargonFound: Int
    public let jargonTotal: Int
    public let jargonRecall: Double
    public let wer: Double?
    public let transcribedText: String
    public let chunked: Bool
    public let averageChunkSeconds: Double?
    public let chunkCount: Int?
}

//MARK: - EchoBench Runner
public enum EchoBench {
    private static let signposter = OSSignposter(subsystem: "com.projectecho.Echo", category: "Benchmark")

 ///Executes benchmark suite using specified options and prints structured reports.
    @discardableResult
    public static func run(options: EchoBenchOptions) -> EchoBenchResult? {
        print("=================================================================")
        print("⚡ Project Echo: Automated Benchmark Suite (EchoBench)")
        print("=================================================================")
        print("💻 Hardware: \(ProcessInfo.processInfo.operatingSystemVersionString) (\(HardwareGuidance.physicalMemoryGB) GB Unified Memory)")
        print("📦 Model:    \(options.modelPath)")
        print("⚙️ Settings: CoreML requested = \(options.useCoreML), Iterations = \(options.runs)")

        guard FileManager.default.fileExists(atPath: options.modelPath) else {
            print("❌ Error: Model weights file not found at '\(options.modelPath)'.")
            return nil
        }

 //1. Cold Load Measurement
        print("\n▶️ [1/4] Measuring cold model load time...")
        let coldSignpostID = signposter.makeSignpostID()
        let coldInterval = signposter.beginInterval("ColdModelLoad", id: coldSignpostID)
        let coldStart = CFAbsoluteTimeGetCurrent()

        guard let coldEngine = try? WhisperEngine(modelPath: options.modelPath, useGPU: true, useCoreML: options.useCoreML) else {
            print("❌ Error: Failed to initialize WhisperEngine for benchmark.")
            return nil
        }
        let coldElapsed = CFAbsoluteTimeGetCurrent() - coldStart
        signposter.endInterval("ColdModelLoad", coldInterval)

        let isCoreMLActive = coldEngine.isCoreMLActive
        print(String(format: "   • Cold Load Time: %.3fs", coldElapsed))
        print("   • Active Compute: \(isCoreMLActive ? "Apple Neural Engine (ANE) + Metal GPU" : "Apple Metal GPU Only")")
        print("   • whisper.cpp SysInfo: \(WhisperEngine.systemInfo)")

 //2. Prepare Audio
        print("\n▶️ [2/4] Preparing benchmark audio fixture...")
        var audioSamples: [Float] = []
        var effectiveDuration = options.duration

        if let fixtureURL = options.fixtureAudioURL {
            print("   • Loading fixture from '\(fixtureURL.path)'...")
            do {
                audioSamples = try loadAudioFixture(from: fixtureURL)
                effectiveDuration = Double(audioSamples.count) / 16000.0
                print(String(format: "   • Successfully loaded fixture audio: %d samples (%.2fs)", audioSamples.count, effectiveDuration))
            } catch {
                print("❌ Error loading fixture audio: \(error.localizedDescription)")
                return nil
            }
        } else {
            print(String(format: "   • Generating synthetic 16kHz mono audio buffer (%.1fs)...", effectiveDuration))
            audioSamples = generateSyntheticSamples(duration: effectiveDuration)
            print(String(format: "   • Audio Samples: %d (%.2fs)", audioSamples.count, effectiveDuration))
        }

 //3. Warm Inference Runs
        print("\n▶️ [3/4] Executing \(options.runs) warm inference passes with os_signpost...")
        if options.chunked {
            print(String(format: "   • Live-Mode Streaming Slicing Active: %.2fs chunk window", options.chunkSizeSeconds))
        }
        var runTimes: [Double] = []
        var chunkTimes: [Double] = []
        var lastTranscribedText = ""
        let chunkSizeSamples = max(Int(options.chunkSizeSeconds * 16000.0), 4000)

        for runIdx in 1...options.runs {
            let runSignpostID = signposter.makeSignpostID()
            let runInterval = signposter.beginInterval("InferencePass", id: runSignpostID)
            let runStart = CFAbsoluteTimeGetCurrent()

            let text: String
            if options.chunked {
                var chunksText: [String] = []
                var offset = 0
                var chunkIdx = 1
                let totalChunks = max(1, (audioSamples.count + chunkSizeSamples - 1) / chunkSizeSamples)
                while offset < audioSamples.count {
                    let end = min(offset + chunkSizeSamples, audioSamples.count)
                    let slice = Array(audioSamples[offset..<end])
                    let chunkStart = CFAbsoluteTimeGetCurrent()

                    let sliceText = (try? coldEngine.transcribe(samples: slice, initialPrompt: options.initialPrompt)) ?? ""
                    let chunkElapsed = CFAbsoluteTimeGetCurrent() - chunkStart
                    chunkTimes.append(chunkElapsed)
                    if !sliceText.isEmpty {
                        chunksText.append(sliceText)
                    }

                    let sliceDuration = Double(slice.count) / 16000.0
                    let chunkRTF = chunkElapsed / max(sliceDuration, 0.001)
                    let encDuration = coldEngine.lastEncoderDuration
                    print(String(format: "   [Pass %d/%d Chunk %d/%d] (%.2fs) %.3fs (RTF: %.3fx, Encoder: %.3fs)",
                                 runIdx, options.runs, chunkIdx, totalChunks, sliceDuration, chunkElapsed, chunkRTF, encDuration))
                    offset = end
                    chunkIdx += 1
                }
                text = chunksText.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = (try? coldEngine.transcribe(samples: audioSamples, initialPrompt: options.initialPrompt)) ?? ""
            }

            let runElapsed = CFAbsoluteTimeGetCurrent() - runStart
            signposter.endInterval("InferencePass", runInterval)

            runTimes.append(runElapsed)
            lastTranscribedText = text
            let runRTF = runElapsed / effectiveDuration
            print(String(format: "   [Pass %d/%d Total] %.3fs (RTF: %.3fx, >%.1fx real-time)", runIdx, options.runs, runElapsed, runRTF, 1.0 / max(runRTF, 0.001)))
        }

        let avgElapsed = runTimes.reduce(0, +) / Double(runTimes.count)
        let avgRTF = avgElapsed / effectiveDuration
        let avgChunkElapsed = chunkTimes.isEmpty ? nil : (chunkTimes.reduce(0, +) / Double(chunkTimes.count))
        let peakRSS = EchoBenchMetrics.getPeakRSSBytes()
        let peakRSSMB = Double(peakRSS) / (1024.0 * 1024.0)

 //4. Metrics Evaluation
        print("\n▶️ [4/4] Computing accuracy & memory telemetry...")
        let jargonResult = EchoBenchMetrics.computeJargonRecall(hypothesis: lastTranscribedText, terms: options.jargonTerms)

        var werScore: Double? = nil
        if let ref = options.referenceTranscript {
            werScore = EchoBenchMetrics.computeWER(reference: ref, hypothesis: lastTranscribedText)
        }

        print("=================================================================")
        print("📊 EchoBench Final Telemetry Report")
        print("=================================================================")
        print(String(format: "   • Cold Model Load Time:  %.3fs", coldElapsed))
        print(String(format: "   • Average Inference Time: %.3fs (across %d runs)", avgElapsed, options.runs))
        if options.chunked, let avgChunk = avgChunkElapsed {
            print(String(format: "   • Chunked Mode:          Active (Chunk: %.2fs)", options.chunkSizeSeconds))
            print(String(format: "   • Average Chunk Latency:  %.3fs (RTF: %.3fx)", avgChunk, avgChunk / options.chunkSizeSeconds))
        }
        print(String(format: "   • Real-Time Factor (RTF): %.3fx (>%.1fx real-time)", avgRTF, 1.0 / max(avgRTF, 0.001)))
        print(String(format: "   • Peak RSS Memory:        %.2f MB (%llu bytes)", peakRSSMB, peakRSS))
        print("   • Active Compute Device:  \(isCoreMLActive ? "Apple Neural Engine + Metal GPU" : "Apple Metal GPU")")
        print(String(format: "   • Jargon Term Recall:     %d/%d (%.1f%%)", jargonResult.found, jargonResult.total, jargonResult.recall * 100.0))
        if !jargonResult.missing.isEmpty {
            print("   • Unrecognized Jargon:    \(jargonResult.missing.joined(separator: ", "))")
        }
        if let wer = werScore {
            print(String(format: "   • Word Error Rate (WER):  %.2f%%", wer * 100.0))
        }
        print("   • Sample Recognized Output: \"\(lastTranscribedText)\"")
        print("=================================================================")

        coldEngine.freeContext()

        return EchoBenchResult(
            modelPath: options.modelPath,
            useCoreMLRequested: options.useCoreML,
            isCoreMLActive: isCoreMLActive,
            coldLoadSeconds: coldElapsed,
            warmRunElapsedTimes: runTimes,
            averageRunSeconds: avgElapsed,
            audioDurationSeconds: effectiveDuration,
            averageRTF: avgRTF,
            peakRSSBytes: peakRSS,
            jargonFound: jargonResult.found,
            jargonTotal: jargonResult.total,
            jargonRecall: jargonResult.recall,
            wer: werScore,
            transcribedText: lastTranscribedText,
            chunked: options.chunked,
            averageChunkSeconds: avgChunkElapsed,
            chunkCount: chunkTimes.isEmpty ? nil : (chunkTimes.count / options.runs)
        )
    }

 ///Loads an audio file (WAV, AIFF, M4A, etc.) from disk and converts it to 16,000 Hz mono Float32 PCM.
    public static func loadAudioFixture(from url: URL) throws -> [Float] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EchoBenchError.fixtureNotFound(url.path)
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            throw EchoBenchError.fixtureReadFailed("Could not open audio file at '\(url.path)': \(error.localizedDescription)")
        }

        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000.0, channels: 1, interleaved: false) else {
            throw EchoBenchError.fixtureReadFailed("Could not create target 16kHz mono audio format.")
        }

        let fileLength = audioFile.length
        guard fileLength > 0 else {
            return []
        }

        let isTargetDirect = (audioFile.processingFormat.sampleRate == 16000.0 &&
                              audioFile.processingFormat.channelCount == 1 &&
                              audioFile.processingFormat.commonFormat == .pcmFormatFloat32)

        guard let fullInputBuffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: AVAudioFrameCount(fileLength)) else {
            throw EchoBenchError.fixtureReadFailed("Could not allocate PCM buffer of capacity \(fileLength).")
        }

 //ExtAudioFileRead reads in internal chunks. Loop until all frames are read into fullInputBuffer.
        while audioFile.framePosition < audioFile.length {
            let remaining = AVAudioFrameCount(audioFile.length - audioFile.framePosition)
            let chunkSize: AVAudioFrameCount = min(8192, remaining)
            guard let tempBuffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: chunkSize) else { break }
            do {
                try audioFile.read(into: tempBuffer, frameCount: chunkSize)
            } catch {
                throw EchoBenchError.fixtureReadFailed("Could not read PCM data from '\(url.path)': \(error.localizedDescription)")
            }
            guard tempBuffer.frameLength > 0 else { break }

            let currentFrames = Int(fullInputBuffer.frameLength)
            let framesToCopy = Int(tempBuffer.frameLength)
            let channelCount = Int(audioFile.processingFormat.channelCount)
            for ch in 0..<channelCount {
                if let dest = fullInputBuffer.floatChannelData?[ch], let src = tempBuffer.floatChannelData?[ch] {
                    (dest + currentFrames).initialize(from: src, count: framesToCopy)
                }
            }
            fullInputBuffer.frameLength += tempBuffer.frameLength
        }

        if isTargetDirect, let floatData = fullInputBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: floatData, count: Int(fullInputBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: audioFile.processingFormat, to: targetFormat) else {
            throw EchoBenchError.fixtureReadFailed("Could not create AVAudioConverter from \(audioFile.processingFormat) to \(targetFormat).")
        }

        let sampleRateRatio = 16000.0 / audioFile.processingFormat.sampleRate
        let targetFrameCapacity = AVAudioFrameCount(Double(fullInputBuffer.frameLength) * sampleRateRatio) + 256
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: targetFrameCapacity) else {
            throw EchoBenchError.fixtureReadFailed("Could not allocate output PCM buffer.")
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
            return fullInputBuffer
        }

        let status = converter.convert(to: outputBuffer, error: &conversionError, withInputFrom: inputBlock)
        if let err = conversionError {
            throw EchoBenchError.fixtureReadFailed("Audio conversion failed: \(err.localizedDescription)")
        }
        guard (status == .haveData || status == .inputRanDry), let floatData = outputBuffer.floatChannelData?[0] else {
            throw EchoBenchError.fixtureReadFailed("Audio conversion yielded no data (status: \(status.rawValue)).")
        }

        let count = Int(outputBuffer.frameLength)
        return Array(UnsafeBufferPointer(start: floatData, count: count))
    }

 ///Generates 16kHz mono synthetic audio samples.
    public static func generateSyntheticSamples(duration: Double) -> [Float] {
        let sampleCount = Int(16000.0 * duration)
        var samples = [Float]()
        samples.reserveCapacity(sampleCount)
        for i in 0..<sampleCount {
            let t = Double(i) / 16000.0
 //440 Hz standard concert pitch sine wave at 0.4 volume
            samples.append(Float(sin(2.0 * Double.pi * 440.0 * t) * 0.4))
        }
        return samples
    }
}
