import Foundation
import AppKit
import AVFoundation

//MARK: - Single-Shot Test CLI Runner
public func runSingleShotTest(recordingDuration: Double, useSynthetic: Bool, modelPath: String) {
    print("=================================================================")
    print("🎙️ Project Echo: Engine Test Runner (\(AppConfig.fullVersionString))")
    print("=================================================================")
    
    let sysInfo = WhisperEngine.systemInfo
    print("⚡ whisper.cpp Engine System Info:\n\(sysInfo)")
    
    guard FileManager.default.fileExists(atPath: modelPath) else {
        print("❌ Model file not found at: \(modelPath)")
        return
    }
    print("✅ Model file located: \(modelPath)")
    
    print("\n🚀 Initializing whisper.cpp context on Metal GPU...")
    guard let engine = try? WhisperEngine(modelPath: modelPath, useGPU: true) else {
        print("❌ Failed to initialize WhisperEngine.")
        return
    }
    print("🎉 SUCCESS: WhisperEngine initialized on Metal GPU! [CoreML active: \(engine.isCoreMLActive)]")
    
    var audioSamples: [Float] = []
    var usedRealMic = false
    
    if !useSynthetic {
        guard AudioCapture.checkMicrophonePermission() else {
            print("❌ Microphone permission not granted.")
            return
        }
        let capture = AudioCapture()
        print("🎙️ Recording for \(recordingDuration) seconds...")
        do {
            try capture.startRecording()
            Thread.sleep(forTimeInterval: recordingDuration)
            audioSamples = capture.stopRecording()
            usedRealMic = true
        } catch {
            print("❌ Capture error: \(error.localizedDescription)")
            return
        }
    } else {
        let sampleCount = Int(16000.0 * recordingDuration)
        for i in 0..<sampleCount {
            let t = Double(i) / 16000.0
            audioSamples.append(Float(sin(2.0 * Double.pi * 440.0 * t) * 0.5))
        }
    }
    
    let stats = AudioCapture.computeAudioStatistics(audioSamples)
    print(String(format: "📊 Audio: %.2fs (%d samples), Peak: %.3f, RMS: %.3f", stats.duration, audioSamples.count, stats.peak, stats.rms))
    
    let start = CFAbsoluteTimeGetCurrent()
    guard let text = try? engine.transcribe(samples: audioSamples, initialPrompt: "Obsidian, Zettelkasten, Antigravity, YAML, Echo, Whisper") else {
        print("❌ Transcription failed.")
        return
    }
    let elapsed = CFAbsoluteTimeGetCurrent() - start
    let rtf = elapsed / stats.duration
    print(String(format: "⏱️ Transcribed in %.3fs (RTF: %.3fx, >%.1fx real-time)", elapsed, rtf, 1.0 / max(rtf, 0.001)))
    print("📝 Output: \"\(text)\"")
    
    if usedRealMic {
        AudioCapture.clearEmergencyBuffer()
        print("🎯 Single-shot inference test verified successfully.")
    }
}

//MARK: - Status Command
public func printStatus(config: AppConfig) {
    print("=================================================================")
    print("🎙️ Project Echo: System & Environment Diagnostics (\(AppConfig.fullVersionString))")
    print("=================================================================")
    print("📦 Bundle ID: com.projectecho.Echo")
    print("📁 App Support: ~/Library/Application Support/ProjectEcho")
    print("📁 Logs: ~/Library/Logs/ProjectEcho")
    print("⚙️ Config Values:")
    print("   • Primary Shortcut:   \(config.isPrimaryShortcutBound ? config.primaryShortcut : "Disabled / Unbound")")
    print("   • Secondary Shortcut: \(config.isSecondaryShortcutBound ? config.secondaryShortcut : "Disabled / Unbound")")
    print("   • Model Path:         \(config.resolvedModelPath) (Exists: \(FileManager.default.fileExists(atPath: config.resolvedModelPath)))")
    print("   • Neural Engine Offload: \(config.neuralEngineEncoder.displayName)")
    print("   • Safety Cutoff:      \(config.maxRecordSeconds)s (default 180s, max 600s)")
    print("   • Inbox Dump Path:    \(config.resolvedInboxDumpPath)")
    print("   • Debug Logging:      \(config.debug)")
    print("🔒 Permissions:")
    print("   • Microphone:                 \(AudioCapture.checkMicrophonePermission() ? "✅ Granted" : "⚠️ Not Granted")")
    print("   • System Audio Capture:       ✅ Ready (Core Audio Process Tap)")
}

//MARK: - Loopback Diagnostic Runner
public func runLoopbackTest(duration: Double) {
    print("=================================================================")
    print("🔊 Project Echo: System Audio Loopback Diagnostic")
    print("=================================================================")
    print("🔒 System Audio Capture: Native Core Audio Process Tap (driverless, macOS 15+)")
    
    final class LoopbackStatsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sampleCount = 0
        private var chunkCount = 0
        private var maxLevel: Float = 0.0

        func record(samples: [Float]) {
            lock.lock()
            defer { lock.unlock() }
            chunkCount += 1
            sampleCount += samples.count
        }

        func record(peak: Float) {
            lock.lock()
            defer { lock.unlock() }
            if peak > maxLevel {
                maxLevel = peak
            }
        }

        var snapshot: (samples: Int, chunks: Int, peak: Float) {
            lock.lock()
            defer { lock.unlock() }
            return (sampleCount, chunkCount, maxLevel)
        }
    }

    print("🎙️ Initializing Core Audio process tap audio stream...")
    let capture = AudioInputSourceFactory.makeSystemAudioSource()
    let stats = LoopbackStatsBox()

    capture.onSamplesCaptured = { chunk in
        stats.record(samples: chunk)
    }

    capture.onAudioLevel = { _, peak in
        stats.record(peak: peak)
    }

    final class StartResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Void, Error> = .success(())
        func set(_ result: Result<Void, Error>) { lock.lock(); value = result; lock.unlock() }
        func get() -> Result<Void, Error> { lock.lock(); defer { lock.unlock() }; return value }
    }
    let startSemaphore = DispatchSemaphore(value: 0)
    let startResultBox = StartResultBox()
    capture.startStreaming { result in
        startResultBox.set(result)
        startSemaphore.signal()
    }
    startSemaphore.wait()
    if case .failure(let error) = startResultBox.get() {
        print("❌ Failed to start Core Audio process tap stream: \(error.localizedDescription)")
        return
    }

    print("▶️ Recording system audio for \(String(format: "%.1f", duration))s (play some audio to test)...")
    let start = CFAbsoluteTimeGetCurrent()
    while CFAbsoluteTimeGetCurrent() - start < duration {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    capture.stopStreaming()
    let elapsed = CFAbsoluteTimeGetCurrent() - start
    let summary = stats.snapshot

    print("⏹️ Stopped capture.")
    print("📊 Diagnostics:")
    print("   • Elapsed Time: \(String(format: "%.2f", elapsed))s")
    print("   • Audio Chunks: \(summary.chunks)")
    print("   • Samples Captured (16kHz mono): \(summary.samples)")
    print("   • Peak Audio Level: \(String(format: "%.3f", summary.peak))")

    if summary.chunks > 0 {
        print("✅ System audio loopback capture verified successfully.")
    } else {
        print("⚠️ Stream ran but received 0 audio chunks. (Silence or audio paused?)")
    }
}

//MARK: - Diarization Benchmark CLI Runner
public func runDiarizationBench(wavPath: String) async {
    print("=================================================================")
    print("🎙️ Project Echo: Diarization Benchmark Replay")
    print("=================================================================")
    print("📁 Audio Fixture: \(wavPath)")

    let fileURL = URL(fileURLWithPath: wavPath)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
        print("❌ Fixture not found at: \(wavPath)")
        return
    }

    let allSamples: [Float]
    do {
        allSamples = try EchoBench.loadAudioFixture(from: fileURL)
    } catch {
        print("❌ Failed to load audio file: \(error.localizedDescription)")
        return
    }

    let totalDuration = Double(allSamples.count) / 16000.0
    print(String(format: "📊 Loaded %.2fs (%d samples at 16kHz)", totalDuration, allSamples.count))

    let diarizer = SpeakerDiarizer()
    do {
        try await diarizer.prepare()
    } catch {
        print("❌ Failed to prepare SpeakerDiarizer: \(error.localizedDescription)")
        return
    }

    print("\n▶️ Running rolling-prefix passes (10s stride)...")
    let col1 = "Pass".padding(toLength: 6, withPad: " ", startingAt: 0)
    let col2 = "Prefix".padding(toLength: 8, withPad: " ", startingAt: 0)
    let col3 = "Clusters".padding(toLength: 12, withPad: " ", startingAt: 0)
    let col4 = "Qualified".padding(toLength: 12, withPad: " ", startingAt: 0)
    let col5 = "MintedNext".padding(toLength: 12, withPad: " ", startingAt: 0)
    let col6 = "Time".padding(toLength: 8, withPad: " ", startingAt: 0)
    print("\(col1) | \(col2) | \(col3) | \(col4) | \(col5) | \(col6)")
    print("-------------------------------------------------------------------------")

    var sessionIntervals: [TranscriptFormatter.LabeledInterval] = []
    var nextSpeakerIndex: Int = 0
    var passCount = 0
    let stepSeconds: Double = 10.0
    var currentPrefix: Double = 10.0

    let benchStart = CFAbsoluteTimeGetCurrent()

    while currentPrefix <= totalDuration + 0.001 {
        passCount += 1
        let sampleCount = min(allSamples.count, Int(currentPrefix * 16000.0))
        let prefixSamples = Array(allSamples[0..<sampleCount])

        let passStart = CFAbsoluteTimeGetCurrent()
        var segments: [SpeakerSegment] = []
        do {
            segments = try await diarizer.diarize(samples: prefixSamples)
        } catch {
            print("❌ Pass \(passCount) failed: \(error.localizedDescription)")
        }
        let passDur = CFAbsoluteTimeGetCurrent() - passStart

        var folded = Set<String>()
        let (_, newIntervals) = TranscriptFormatter.matchClustersByOverlap(
            speakerSegments: segments,
            previousIntervals: sessionIntervals,
            nextAvailableIndex: &nextSpeakerIndex,
            foldedClusters: &folded
        )
        sessionIntervals = newIntervals

        let distinctClusters = Set(segments.map(\.speakerId))
        let qualifiedCount = distinctClusters.subtracting(folded).count

        print(String(
            format: "%-6d | %-7.1fs | %-12d | %-12d | %-12d | %-7.2fs",
            passCount,
            currentPrefix,
            distinctClusters.count,
            qualifiedCount,
            nextSpeakerIndex,
            passDur
        ))

        currentPrefix += stepSeconds
    }

    let totalBenchTime = CFAbsoluteTimeGetCurrent() - benchStart
    print("-------------------------------------------------------------------------")
    print(String(format: "⏱️ Completed %d passes in %.2fs (avg %.2fs/pass)", passCount, totalBenchTime, totalBenchTime / Double(max(1, passCount))))
    print("🏷️ Total distinct speakers minted in rolling passes: \(nextSpeakerIndex)")

 //Run Stage 2 full pass
    print("\n▶️ Running Stage 2 offline diarization on full audio...")
    let s2Start = CFAbsoluteTimeGetCurrent()
    let stage2Segments: [SpeakerSegment]
    do {
        stage2Segments = try await diarizer.diarize(samples: allSamples)
    } catch {
        print("❌ Stage 2 failed: \(error.localizedDescription)")
        return
    }
    let s2Dur = CFAbsoluteTimeGetCurrent() - s2Start
    let s2Distinct = Set(stage2Segments.map(\.speakerId))
    print(String(format: "⏱️ Stage 2 completed in %.2fs: %d segments across %d cluster(s)", s2Dur, stage2Segments.count, s2Distinct.count))

 //Match Stage 2 clusters against session intervals using shared TranscriptFormatter logic
    let stage2Map = TranscriptFormatter.matchStage2Clusters(
        segments: stage2Segments,
        sessionIntervals: sessionIntervals,
        nextSpeakerIndex: nextSpeakerIndex
    )

    print("🏷️ Final Stage 2 Cluster Map: \(stage2Map)")
    let finalLetters = Set(stage2Map.values).sorted()
    print("🎉 Final Speaker Labels: \(finalLetters.joined(separator: ", "))")
}

