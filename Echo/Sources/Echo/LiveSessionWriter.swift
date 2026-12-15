import Foundation
import AVFoundation


//MARK: - Scrubbing Sidecar Models (MD4, Milestone 12.1)

public struct SidecarSegment: Codable, Sendable, Equatable {
    public let index: Int
    public let t0: Double
    public let t1: Double
    public let text: String
    public let speaker: String?
    public let qualityScore: Float?
    public let isUncertain: Bool
    public let flags: [String]

    public init(
        index: Int,
        t0: Double,
        t1: Double,
        text: String,
        speaker: String?,
        qualityScore: Float?,
        isUncertain: Bool,
        flags: [String]
    ) {
        self.index = index
        self.t0 = t0
        self.t1 = t1
        self.text = text
        self.speaker = speaker
        self.qualityScore = qualityScore
        self.isUncertain = isUncertain
        self.flags = flags
    }

    enum CodingKeys: String, CodingKey {
        case index, t0, t1, text, speaker, qualityScore, isUncertain, flags
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encode(t0, forKey: .t0)
        try container.encode(t1, forKey: .t1)
        try container.encode(text, forKey: .text)
        if let speaker = speaker {
            try container.encode(speaker, forKey: .speaker)
        } else {
            try container.encodeNil(forKey: .speaker)
        }
        if let qualityScore = qualityScore {
            try container.encode(qualityScore, forKey: .qualityScore)
        } else {
            try container.encodeNil(forKey: .qualityScore)
        }
        try container.encode(isUncertain, forKey: .isUncertain)
        try container.encode(flags, forKey: .flags)
    }
}

public struct SidecarData: Codable, Sendable {
    public let schemaVersion: Int
    public let sessionId: String
    public let hasAudio: Bool
    public let audioFile: String?
    public let audioFilePath: String?
    public let sampleRate: Int
    public let durationSeconds: Double
    public let labelsFinal: Bool
    public let stage2Status: String?
    public let speakerCount: Int?
    public let stage2ClusterDurations: [String: Double]?
    public let segments: [SidecarSegment]

    public init(
        schemaVersion: Int = 1,
        sessionId: String,
        hasAudio: Bool,
        audioFile: String?,
        audioFilePath: String?,
        sampleRate: Int = 16000,
        durationSeconds: Double,
        labelsFinal: Bool = true,
        stage2Status: String? = nil,
        speakerCount: Int? = nil,
        stage2ClusterDurations: [String: Double]? = nil,
        segments: [SidecarSegment]
    ) {
        self.schemaVersion = schemaVersion
        self.sessionId = sessionId
        self.hasAudio = hasAudio
        self.audioFile = audioFile
        self.audioFilePath = audioFilePath
        self.sampleRate = sampleRate
        self.durationSeconds = durationSeconds
        self.labelsFinal = labelsFinal
        self.stage2Status = stage2Status
        self.speakerCount = speakerCount
        self.stage2ClusterDurations = stage2ClusterDurations
        self.segments = segments
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, sessionId, hasAudio, audioFile, audioFilePath, sampleRate, durationSeconds, labelsFinal, stage2Status, speakerCount, stage2ClusterDurations, segments
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(hasAudio, forKey: .hasAudio)
        if let audioFile = audioFile {
            try container.encode(audioFile, forKey: .audioFile)
        } else {
            try container.encodeNil(forKey: .audioFile)
        }
        if let audioFilePath = audioFilePath {
            try container.encode(audioFilePath, forKey: .audioFilePath)
        } else {
            try container.encodeNil(forKey: .audioFilePath)
        }
        try container.encode(sampleRate, forKey: .sampleRate)
        try container.encode(durationSeconds, forKey: .durationSeconds)
        try container.encode(labelsFinal, forKey: .labelsFinal)
        if let stage2Status = stage2Status {
            try container.encode(stage2Status, forKey: .stage2Status)
        } else {
            try container.encodeNil(forKey: .stage2Status)
        }
        if let speakerCount = speakerCount {
            try container.encode(speakerCount, forKey: .speakerCount)
        }
        if let stage2ClusterDurations = stage2ClusterDurations {
            try container.encode(stage2ClusterDurations, forKey: .stage2ClusterDurations)
        }
        try container.encode(segments, forKey: .segments)
    }
}

///Handles real-time streaming persistence for continuous live dictation sessions.
///
///Features:
///- Writes `Live-Session-YYYYMMDD-HHMMSS.md` with strict `0o600` POSIX permissions.
///- Atomic `F_FULLFSYNC` flushing after every transcribed phrase to guarantee crash resilience.
///- Optional Date-Partitioned Audio Vault: streams 16kHz audio to `Recordings/YYYY-MM-DD/Echo-*.{m4a|wav}`.
///- Conforms to the Core Transparency & User Trust Principle.
public final class LiveSessionWriter: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var dumpDirectory: URL
        public var modelName: String
        public var archiveAudio: Bool
        public var archiveFormat: String // "m4a" or "wav"
        public var enableTranslationFile: Bool

        public init(
            dumpDirectory: URL,
            modelName: String = "whisper-large-turbo",
            archiveAudio: Bool = false,
            archiveFormat: String = "wav",
            enableTranslationFile: Bool = false
        ) {
            self.dumpDirectory = dumpDirectory
            self.modelName = modelName
            self.archiveAudio = archiveAudio
            self.archiveFormat = archiveFormat
            self.enableTranslationFile = enableTranslationFile
        }
    }

    public static var tempAudioDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("ProjectEcho/TempAudio", isDirectory: true)
    }

    public let sessionId: String
    public let sessionStartDate: Date
    public let markdownFileURL: URL
    public private(set) var translationMarkdownFileURL: URL?
    public private(set) var audioArchiveURL: URL?
    public let isTemporaryAudio: Bool
    public var sidecarFileURL: URL {
        config.dumpDirectory.appendingPathComponent("Live-Session-\(self.sessionId).json")
    }

    private let config: Configuration
    private let lock = NSLock()
    private var sessionEndDate: Date = Date()
    
 //File Handles
    private var markdownFileHandle: FileHandle?
    private var translationFileHandle: FileHandle?
    private var audioFile: AVAudioFile?
    private var pcmFloatFormat: AVAudioFormat?
    
    private var phraseCount: Int = 0
    private var translationPhraseCount: Int = 0
    private var totalSamplesArchived: Int = 0
    private var isClosed: Bool = false

    public init(config: Configuration, startDate: Date = Date()) throws {
        self.config = config
        self.sessionStartDate = startDate

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        self.sessionId = formatter.string(from: startDate)

 //Ensure dump directory exists
        try FileManager.default.createDirectory(at: config.dumpDirectory, withIntermediateDirectories: true)

 //1. Setup Markdown Session File
        let mdFilename = "Live-Session-\(self.sessionId).md"
        self.markdownFileURL = config.dumpDirectory.appendingPathComponent(mdFilename)

 //Setup audio archive URL (permanent or temporary cache)
        if config.archiveAudio {
            self.isTemporaryAudio = false
            let dayFormatter = DateFormatter()
            dayFormatter.locale = Locale(identifier: "en_US_POSIX")
            dayFormatter.dateFormat = "yyyy-MM-dd"
            let dayFolder = dayFormatter.string(from: startDate)

            let recordingsDir = config.dumpDirectory.appendingPathComponent("Recordings/\(dayFolder)")
            try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

            let ext = (config.archiveFormat.lowercased() == "wav") ? "wav" : "m4a"
            let audioFilename = "Echo-Live-Session-\(self.sessionId).\(ext)"
            self.audioArchiveURL = recordingsDir.appendingPathComponent(audioFilename)
        } else {
            self.isTemporaryAudio = true
            let tempDir = LiveSessionWriter.tempAudioDirectory
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let pid = ProcessInfo.processInfo.processIdentifier
            let unique = UUID().uuidString.prefix(8)
            let audioFilename = "Echo-Temp-\(pid)-\(self.sessionId)-\(unique).wav"
            self.audioArchiveURL = tempDir.appendingPathComponent(audioFilename)
        }

 //Create Markdown file with 0o600 permissions
        let initialContent = makeInitialFrontmatter(startDate: startDate)
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        
        if FileManager.default.fileExists(atPath: markdownFileURL.path) {
            try? FileManager.default.removeItem(at: markdownFileURL)
        }
        FileManager.default.createFile(atPath: markdownFileURL.path, contents: initialContent.data(using: .utf8), attributes: ownerOnly)
        self.markdownFileHandle = try FileHandle(forWritingTo: markdownFileURL)
        self.markdownFileHandle?.seekToEndOfFile()

 //Setup optional paired translation file if enabled
        if config.enableTranslationFile {
            let trFilename = "Live-Session-\(self.sessionId)-TR.md"
            let trURL = config.dumpDirectory.appendingPathComponent(trFilename)
            self.translationMarkdownFileURL = trURL
            let trInitialContent = makeInitialTranslationFrontmatter(startDate: startDate)
            if FileManager.default.fileExists(atPath: trURL.path) {
                try? FileManager.default.removeItem(at: trURL)
            }
            FileManager.default.createFile(atPath: trURL.path, contents: trInitialContent.data(using: .utf8), attributes: ownerOnly)
            self.translationFileHandle = try? FileHandle(forWritingTo: trURL)
            self.translationFileHandle?.seekToEndOfFile()
        }

 //2. Setup Audio Archive Sink (temporary or permanent)
        if let audioURL = self.audioArchiveURL {
            let format = isTemporaryAudio ? "wav" : config.archiveFormat
            try setupAudioSink(at: audioURL, format: format)
        }
    }

 ///Appends a newly transcribed phrase to the Markdown file and executes atomic fsync.
 ///In accordance with lite, prefixes the line with the input source ([Mic] or [System])
 ///and formats optional speaker identity (reserved for M2 diarization).
    public func appendTranscript(
        phrase: String,
        timestamp: Date = Date(),
        source: AudioInputMode = .microphone,
        speaker: String? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }

        guard !isClosed, let handle = markdownFileHandle else { return }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        phraseCount += 1
        let sourceTag = "[\(source.shortLabel)]"
        let speakerTag = speaker.map { " \($0):" } ?? ""
 //was "\n\n" - a full Markdown paragraph break per
 //phrase, which reads as excessive whitespace between short lines. " \n" is a
 //Markdown hard line break (two trailing spaces + one newline): still one phrase
 //per line in every viewer (raw text, Obsidian source/live-preview, or rendered
 //reading view under strict CommonMark), but without the paragraph-sized gap.
        let textToAppend = "\(sourceTag)\(speakerTag) \(trimmed)  \n"
        if let data = textToAppend.data(using: .utf8) {
            handle.write(data)
            flushToDisk(handle: handle)
        }
    }

 ///Appends a newly translated phrase to the paired translation Markdown file (-TR.md) and executes atomic fsync.
    public func appendTranslation(
        phrase: String,
        timestamp: Date = Date(),
        source: AudioInputMode = .microphone,
        speaker: String? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }

        guard !isClosed else { return }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if translationFileHandle == nil {
            let trFilename = "Live-Session-\(self.sessionId)-TR.md"
            let trURL = config.dumpDirectory.appendingPathComponent(trFilename)
            self.translationMarkdownFileURL = trURL
            let trInitialContent = makeInitialTranslationFrontmatter(startDate: sessionStartDate)
            let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            if !FileManager.default.fileExists(atPath: trURL.path) {
                FileManager.default.createFile(atPath: trURL.path, contents: trInitialContent.data(using: .utf8), attributes: ownerOnly)
            }
            self.translationFileHandle = try? FileHandle(forWritingTo: trURL)
            self.translationFileHandle?.seekToEndOfFile()
        }

        guard let handle = translationFileHandle else { return }
        translationPhraseCount += 1
        let sourceTag = "[\(source.shortLabel)]"
        let speakerTag = speaker.map { " \($0):" } ?? ""
 //see appendTranscript's comment above - same swap
 //from a full paragraph break to a Markdown hard line break.
        let textToAppend = "\(sourceTag)\(speakerTag) \(trimmed)  \n"
        if let data = textToAppend.data(using: .utf8) {
            handle.write(data)
            flushToDisk(handle: handle)
        }
    }

 ///Appends live 16kHz mono Float32 audio samples to the audio archive sink.
    public func appendAudioSamples(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }

        guard !isClosed, let audioFile = self.audioFile, let pcmFormat = self.pcmFloatFormat, !samples.isEmpty else {
            return
        }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else {
            return
        }
        pcmBuffer.frameLength = frameCount

        if let channelData = pcmBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { srcPtr in
                if let base = srcPtr.baseAddress {
                    channelData.initialize(from: base, count: samples.count)
                }
            }
            try? audioFile.write(from: pcmBuffer)
            totalSamplesArchived += samples.count
        }
    }

 ///Closes the session file, flushes remaining buffers, and appends a completion footer.
    @discardableResult
    public func finishSession(duration: TimeInterval? = nil) -> (markdownURL: URL, audioURL: URL?) {
        lock.lock()
        defer { lock.unlock() }

        guard !isClosed else { return (markdownFileURL, audioArchiveURL) }
        isClosed = true

        sessionEndDate = Date()
        let finalDuration = duration ?? sessionEndDate.timeIntervalSince(sessionStartDate)
        let mins = Int(finalDuration) / 60
        let secs = Int(finalDuration) % 60
        let durationFormatted = String(format: "%02d:%02d", mins, secs)

        let footer = """
        ---
        *Session ended: \(sessionEndDate.description)*  
        *Duration: \(durationFormatted) | Phrases: \(phraseCount)*  
        """

        if let handle = markdownFileHandle {
            if let data = footer.data(using: .utf8) {
                handle.write(data)
                flushToDisk(handle: handle)
            }
            handle.closeFile()
            markdownFileHandle = nil
        }

        if let trHandle = translationFileHandle {
            let trFooter = """
            ---
            *Session ended: \(sessionEndDate.description)*  
            *Duration: \(durationFormatted) | Translated Phrases: \(translationPhraseCount)*  
            """
            if let data = trFooter.data(using: .utf8) {
                trHandle.write(data)
                flushToDisk(handle: trHandle)
            }
            trHandle.closeFile()
            translationFileHandle = nil
        }

        audioFile = nil
        pcmFloatFormat = nil

        let finalAudioURL = isTemporaryAudio ? nil : audioArchiveURL
        return (markdownFileURL, finalAudioURL)
    }

 ///Atomically writes data to a destination file with 0o600 permissions and POSIX F_FULLFSYNC.
    private func atomicWrite(_ data: Data, to destinationURL: URL) throws {
        let tempURL = destinationURL.deletingLastPathComponent().appendingPathComponent(".\(destinationURL.lastPathComponent).tmp")
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        if FileManager.default.fileExists(atPath: tempURL.path) {
            try? FileManager.default.removeItem(at: tempURL)
        }
        FileManager.default.createFile(atPath: tempURL.path, contents: data, attributes: ownerOnly)
        if let handle = try? FileHandle(forWritingTo: tempURL) {
            flushToDisk(handle: handle)
            try? handle.close()
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }
        if FileManager.default.fileExists(atPath: tempURL.path) {
            try? FileManager.default.removeItem(at: tempURL)
        }
        try? FileManager.default.setAttributes(ownerOnly, ofItemAtPath: destinationURL.path)
    }

 ///Atomically relabels the session markdown files with the final multi-speaker transcript,
 ///preserving the exact live line format (`[\(sourceTag)] \(speakerTag) \(trimmed) \n`).
    public func relabelSessionFiles(
        segments: [TranscriptSegment],
        translatedSegments: [TranscriptSegment]?,
        duration: TimeInterval
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        let mins = Int(duration) / 60
        let secs = Int(duration) % 60
        let durationFormatted = String(format: "%02d:%02d", mins, secs)

 //1. Relabel primary transcript file (.md) preserving live line format
        let frontmatter = makeInitialFrontmatter(startDate: sessionStartDate)
        var bodyLines: [String] = []
        for seg in segments {
            guard TranscriptFormatter.shouldRenderInTranscript(seg) else { continue }
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceTag = "[\(seg.source?.shortLabel ?? "Mic")]"
            let speakerTag = seg.displaySpeakerLabel.map { " \($0):" } ?? ""
            bodyLines.append("\(sourceTag)\(speakerTag) \(trimmed)  ")
        }
        let body = bodyLines.joined(separator: "\n")
        let footer = """
        ---
        *Session ended: \(sessionEndDate.description)*  
        *Duration: \(durationFormatted) | Phrases: \(bodyLines.count)*  
        """
        let fullContent = "\(frontmatter)\(body)\n\n\(footer)\n"

        if let data = fullContent.data(using: .utf8) {
            try atomicWrite(data, to: markdownFileURL)
        }

 //2. Relabel translation transcript file (-TR.md) if present
        if let trURL = self.translationMarkdownFileURL, let trSegments = translatedSegments, !trSegments.isEmpty {
            let trFrontmatter = makeInitialTranslationFrontmatter(startDate: sessionStartDate)
            var trBodyLines: [String] = []
            for seg in trSegments {
                guard TranscriptFormatter.shouldRenderInTranscript(seg) else { continue }
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let sourceTag = "[\(seg.source?.shortLabel ?? "Mic")]"
                let speakerTag = seg.displaySpeakerLabel.map { " \($0):" } ?? ""
                trBodyLines.append("\(sourceTag)\(speakerTag) \(trimmed)  ")
            }
            let trBody = trBodyLines.joined(separator: "\n")
            let trFooter = """
            ---
            *Session ended: \(sessionEndDate.description)*  
            *Duration: \(durationFormatted) | Translated Phrases: \(trBodyLines.count)*  
            """
            let trFullContent = "\(trFrontmatter)\(trBody)\n\n\(trFooter)\n"

            if let data = trFullContent.data(using: .utf8) {
                try atomicWrite(data, to: trURL)
            }
        }
    }

 ///Atomically writes the scrubbing sidecar JSON (Live-Session-*.json) with 0o600 POSIX permissions.
    @discardableResult
    public func writeSidecar(
        segments: [TranscriptSegment],
        duration: TimeInterval,
        labelsFinal: Bool = true,
        stage2Status: String? = nil,
        speakerCount: Int? = nil,
        stage2ClusterDurations: [String: Double]? = nil
    ) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        let sidecarFilename = "Live-Session-\(self.sessionId).json"
        let sidecarURL = config.dumpDirectory.appendingPathComponent(sidecarFilename)

        var audioRelPath: String? = nil
        var audioAbsPath: String? = nil
        var hasAudioFile = false

        if !isTemporaryAudio, let audioURL = self.audioArchiveURL, FileManager.default.fileExists(atPath: audioURL.path) {
            hasAudioFile = true
            let dayFormatter = DateFormatter()
            dayFormatter.locale = Locale(identifier: "en_US_POSIX")
            dayFormatter.dateFormat = "yyyy-MM-dd"
            let dayFolder = dayFormatter.string(from: sessionStartDate)
            audioRelPath = "Recordings/\(dayFolder)/\(audioURL.lastPathComponent)"
            audioAbsPath = audioURL.path
        }

        let sidecarSegments: [SidecarSegment] = segments.enumerated().map { idx, seg in
            SidecarSegment(
                index: idx,
                t0: Double(seg.t0) / 100.0,
                t1: Double(seg.t1) / 100.0,
                text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines),
                speaker: seg.speakerId,
                qualityScore: seg.qualityScore,
                isUncertain: seg.isUncertain,
                flags: seg.flags
            )
        }

        let sidecarData = SidecarData(
            schemaVersion: 1,
            sessionId: "Live-Session-\(self.sessionId)",
            hasAudio: hasAudioFile,
            audioFile: audioRelPath,
            audioFilePath: audioAbsPath,
            sampleRate: 16000,
            durationSeconds: (duration * 100.0).rounded() / 100.0,
            labelsFinal: labelsFinal,
            stage2Status: stage2Status,
            speakerCount: speakerCount,
            stage2ClusterDurations: stage2ClusterDurations,
            segments: sidecarSegments
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(sidecarData)
        try atomicWrite(data, to: sidecarURL)

        return sidecarURL
    }

 ///Safely deletes the temporary audio recording created for in-session processing.
 ///Returns true if cleaned up or not applicable, false if deletion failed.
    @discardableResult
    public func cleanupTemporaryAudio() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard isTemporaryAudio, let audioURL = self.audioArchiveURL else {
            return true
        }

        if FileManager.default.fileExists(atPath: audioURL.path) {
            do {
                try FileManager.default.removeItem(at: audioURL)
                AppLogger.shared.info("Temporary session audio cleaned up (\(audioURL.lastPathComponent))", subsystem: "LiveSessionWriter")
                self.audioArchiveURL = nil
                return true
            } catch {
                AppLogger.shared.error("Failed to delete temporary audio file at \(audioURL.path): \(error.localizedDescription)", subsystem: "LiveSessionWriter", error: error)
                return false
            }
        }
        self.audioArchiveURL = nil
        return true
    }

 ///Discards the session by closing all file handles and removing in-progress
 ///markdown and audio archive files from disk.
    public func discardSession() {
        lock.lock()
        defer { lock.unlock() }

        guard !isClosed else { return }
        isClosed = true

        if let handle = markdownFileHandle {
            handle.closeFile()
            markdownFileHandle = nil
        }
        if let trHandle = translationFileHandle {
            trHandle.closeFile()
            translationFileHandle = nil
        }
        audioFile = nil
        pcmFloatFormat = nil

 //Delete in-progress markdown session file
        try? FileManager.default.removeItem(at: markdownFileURL)

 //Delete in-progress translation session file if present
        if let trURL = translationMarkdownFileURL {
            try? FileManager.default.removeItem(at: trURL)
        }

 //Delete in-progress audio archive if present (permanent or temporary)
        if let audioURL = audioArchiveURL {
            try? FileManager.default.removeItem(at: audioURL)
            audioArchiveURL = nil
        }

 //Delete in-progress sidecar file if present
        let sidecarURL = config.dumpDirectory.appendingPathComponent("Live-Session-\(self.sessionId).json")
        try? FileManager.default.removeItem(at: sidecarURL)
    }

    deinit {
        finishSession()
    }

 //MARK: - Private Setup & Helpers

    private func makeInitialTranslationFrontmatter(startDate: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let dateString = formatter.string(from: startDate)

        var audioRelPath = ""
        if !isTemporaryAudio, let audioURL = self.audioArchiveURL {
            let dayFormatter = DateFormatter()
            dayFormatter.locale = Locale(identifier: "en_US_POSIX")
            dayFormatter.dateFormat = "yyyy-MM-dd"
            let dayFolder = dayFormatter.string(from: startDate)
            audioRelPath = "Recordings/\(dayFolder)/\(audioURL.lastPathComponent)"
        }

        let pairedTranscriptName = "Live-Session-\(sessionId).md"

        return """
        ---
        type: live-session-translation
        date: \(dateString)
        model: \(config.modelName)
        session_id: "\(sessionId)"
        target_language: "en"
        paired_transcript: "\(pairedTranscriptName)"
        audio_backup: "\(audioRelPath)"
        ---

        # 🌐 Live Translation Session (EN) - \(dateString)

        
        """
    }

    private func makeInitialFrontmatter(startDate: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let dateString = formatter.string(from: startDate)

        var audioRelPath = ""
        if !isTemporaryAudio, let audioURL = self.audioArchiveURL {
            let dayFormatter = DateFormatter()
            dayFormatter.locale = Locale(identifier: "en_US_POSIX")
            dayFormatter.dateFormat = "yyyy-MM-dd"
            let dayFolder = dayFormatter.string(from: startDate)
            audioRelPath = "Recordings/\(dayFolder)/\(audioURL.lastPathComponent)"
        }

        return """
        ---
        type: live-session
        date: \(dateString)
        model: \(config.modelName)
        session_id: "\(sessionId)"
        audio_backup: "\(audioRelPath)"
        ---

        # 🎙️ Live Transcription Session — \(dateString)

        
        """
    }

    private func setupAudioSink(at fileURL: URL, format: String) throws {
        guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: 16000.0,
                                           channels: 1,
                                           interleaved: false) else {
            return
        }
        self.pcmFloatFormat = pcmFormat

 //Ensure target file is created with 0o600 permissions
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])

        if format.lowercased() == "wav" {
 //Uncompressed 16kHz 16-bit mono WAV
            let wavSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            self.audioFile = try AVAudioFile(forWriting: fileURL, settings: wavSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } else {
 //Compressed AAC (.m4a) mono at 16kHz
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000.0,
                AVNumberOfChannelsKey: 1
            ]
            self.audioFile = try AVAudioFile(forWriting: fileURL, settings: aacSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
    }

 ///Flushes unwritten OS buffers to physical disk using POSIX F_FULLFSYNC.
    private func flushToDisk(handle: FileHandle) {
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_FULLFSYNC)
    }

 //MARK: - Static Cleanup Utility

 ///Deletes all live session Markdown files and associated recordings in the given dump directory.
 ///Returns the number of files deleted.
    @discardableResult
    public static func deleteAllLiveSessionFiles(in folderURL: URL) -> Int {
        let fm = FileManager.default
        var deletedCount = 0

 //1. Delete Live-Session-*.md and root Live-Session-*.wav/.m4a in the dump directory
        if let contents = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil) {
            for file in contents {
                let name = file.lastPathComponent
                if name.hasPrefix("Live-Session-") && (name.hasSuffix(".md") || name.hasSuffix(".wav") || name.hasSuffix(".m4a") || name.hasSuffix(".json")) {
                    if (try? fm.removeItem(at: file)) != nil {
                        deletedCount += 1
                    }
                }
            }
        }

 //2. Delete contents of Recordings/ subfolder if present
        let recordingsURL = folderURL.appendingPathComponent("Recordings")
        if fm.fileExists(atPath: recordingsURL.path) {
            if let dateFolders = try? fm.contentsOfDirectory(at: recordingsURL, includingPropertiesForKeys: nil) {
                for dateFolder in dateFolders {
                    if let files = try? fm.contentsOfDirectory(at: dateFolder, includingPropertiesForKeys: nil) {
                        for f in files {
                            if (try? fm.removeItem(at: f)) != nil {
                                deletedCount += 1
                            }
                        }
                    }
                    try? fm.removeItem(at: dateFolder)
                }
            }
        }

        return deletedCount
    }
}
