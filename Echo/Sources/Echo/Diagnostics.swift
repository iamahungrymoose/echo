import Foundation
import Darwin

//MARK: - Log Severity Levels
public enum LogLevel: String {
    case debug = "DEBUG"
    case info  = "INFO"
    case warn  = "WARN"
    case error = "ERROR"
}

//MARK: - App Logger
///Records operational events, diagnostics, and UI actions.
///CRITICAL: Zero dictated voice content is ever recorded in this log.
public final class AppLogger {
    public static let shared = AppLogger()

 ///The activity log's on-disk location. Accessing this (or `.shared` at all)
 ///guarantees the file exists with 0o600 permissions, since `init` creates
 ///or re-enforces that before this property can ever be read - callers should
 ///use this instead of reconstructing the path themselves.
    public var fileURL: URL { logFileURL }

    public var isDebugEnabled: Bool = false
    private let logQueue = DispatchQueue(label: "com.projectecho.Echo.LoggerQueue", qos: .utility)
    private let fileManager = FileManager.default
    private let logFileURL: URL
    private let rotatedLogFileURL: URL
    private var fileHandle: FileHandle?
    
 //activity.log is meant to grow forever across
 //however long Echo stays installed, with no telemetry phoning anything home to
 //prune it remotely - so without a cap it just accumulates disk forever. Capped
 //at 5MB with a single rotated backup (activity.log -> activity.log.1), the same
 //shape as a standard `logrotate` maxsize=1 policy: once the live file would
 //exceed the cap, it's renamed to.1 (clobbering whatever was there) and a fresh
 //file is started. That bounds total disk to ~2x the cap and means "the oldest
 //stuff" ages out a whole rotation at a time rather than being silently
 //half-overwritten mid-file, which would corrupt whatever entry the write landed
 //in. Checked with a running byte counter (not a stat per write) since this
 //runs on every single log line.
    private static let maxLogFileSize: UInt64 = 5 * 1024 * 1024
    private var currentFileSize: UInt64 = 0
    
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
    
    private init() {
        let logsDir = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ProjectEcho", isDirectory: true)
        try? fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true, attributes: nil)
        self.logFileURL = logsDir.appendingPathComponent("activity.log")
        self.rotatedLogFileURL = logsDir.appendingPathComponent("activity.log.1")
        
 //Open or create log file
        if !fileManager.fileExists(atPath: logFileURL.path) {
            fileManager.createFile(atPath: logFileURL.path, contents: nil, attributes: [
                .posixPermissions: 0o600
            ])
        } else {
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFileURL.path)
        }
        self.fileHandle = try? FileHandle(forWritingTo: logFileURL)
 //offsetInFile after seeking to end is the file's exact current byte size -
 //avoids the NSNumber/FileAttributeKey.size cast dance for the same answer.
        self.currentFileSize = self.fileHandle?.seekToEndOfFile() ?? 0
        
 //Environment flag check
        if ProcessInfo.processInfo.environment["ECHO_DEBUG"] == "1" {
            self.isDebugEnabled = true
        }
    }
    
    deinit {
        try? fileHandle?.close()
    }
    
 ///Must only be called on `logQueue`. Renames the current log to the single
 ///rotated backup (overwriting any prior one) and starts a fresh, empty file.
    private func rotateLogFileIfNeeded(nextWriteSize: Int) {
        guard currentFileSize + UInt64(nextWriteSize) > Self.maxLogFileSize else { return }
        try? fileHandle?.close()
        fileHandle = nil
        _ = try? fileManager.removeItem(at: rotatedLogFileURL)
 //moveItem was previously `try?`'d and ignored -
 //if it failed (permissions, disk full, anything), the code fell through to
 //createFile at the SAME logFileURL unconditionally, which overwrites an
 //existing file's contents. That would silently destroy the very log data
 //this function exists to preserve, on exactly the failure path where
 //something already went wrong. Now only wipes/starts fresh when the move
 //actually succeeded; otherwise just reopens the existing (un-rotated) file
 //and keeps appending to it, so a failed rotation degrades to "log grows
 //past 5MB this one time" instead of "log data lost."
        let moveSucceeded: Bool
        do {
            try fileManager.moveItem(at: logFileURL, to: rotatedLogFileURL)
            moveSucceeded = true
        } catch {
            moveSucceeded = false
        }
        if moveSucceeded {
            fileManager.createFile(atPath: logFileURL.path, contents: nil, attributes: [
                .posixPermissions: 0o600
            ])
            currentFileSize = 0
        }
        fileHandle = try? FileHandle(forWritingTo: logFileURL)
        if moveSucceeded {
 //Freshly created above - nothing to seek past.
        } else {
            currentFileSize = fileHandle?.seekToEndOfFile() ?? currentFileSize
        }
    }
    
    public func debug(_ message: String, subsystem: String = "Engine") {
        guard isDebugEnabled else { return }
        log(level: .debug, subsystem: subsystem, message: message)
    }
    
    public func info(_ message: String, subsystem: String = "Engine") {
        log(level: .info, subsystem: subsystem, message: message)
    }
    
    public func warn(_ message: String, subsystem: String = "Engine") {
        log(level: .warn, subsystem: subsystem, message: message)
    }
    
    public func error(_ message: String, subsystem: String = "Engine", error: Error? = nil) {
        var fullMessage = message
        if let error = error {
            fullMessage += " | Error: \(error.localizedDescription)"
        }
        log(level: .error, subsystem: subsystem, message: fullMessage)
    }
    
    private func log(level: LogLevel, subsystem: String, message: String) {
        let timestamp = dateFormatter.string(from: Date())
        let formatted = "[\(timestamp)] [\(level.rawValue)] [\(subsystem)] \(message)\n"
        
 //Print to console in debug or error
        if isDebugEnabled || level == .error || level == .warn {
            if level == .error {
                fputs("[\(level.rawValue)] [\(subsystem)] \(message)\n", stderr)
            } else {
                print("[\(level.rawValue)] [\(subsystem)] \(message)")
            }
        }
        
        logQueue.async { [weak self] in
            guard let self = self else { return }
            guard let data = formatted.data(using: .utf8) else { return }
            self.rotateLogFileIfNeeded(nextWriteSize: data.count)
            guard let handle = self.fileHandle else { return }
            try? handle.write(contentsOf: data)
            self.currentFileSize += UInt64(data.count)
        }
    }
}

//MARK: - Crash / Unclean Shutdown Detector
///Uses a session marker file to detect if a previous session terminated abnormally without clean cleanup.
public final class CrashDetector {
    public static let shared = CrashDetector()
    
    private let fileManager = FileManager.default
    private let markerURL: URL
 //updateLastState is called from DictationStateMachine's
 //`currentState.didSet` while that class's own `stateLock` is held (every recording
 //start/stop/error transition). A synchronous disk write there means every state
 //change blocks on I/O while holding the lock that guards the hotkey-triggered
 //recording path: on a slow/contended disk that's a real responsiveness hit for
 //something as latency-sensitive as "press hotkey, start recording." Moved onto its
 //own serial queue, same pattern AppLogger/TranscriptSafetyLog already use, so the
 //caller's lock is released immediately and the write happens off to the side.
    private let queue = DispatchQueue(label: "com.projectecho.Echo.CrashDetectorQueue", qos: .utility)
    
    private init() {
        let appSupportDir = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ProjectEcho", isDirectory: true)
        try? fileManager.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: nil)
        self.markerURL = appSupportDir.appendingPathComponent(".session_marker")
    }
    
 ///Checks for previous unclean shutdown and registers current active session marker.
    public func checkAndMarkSessionStart() {
        if fileManager.fileExists(atPath: markerURL.path) {
            if let previousContent = try? String(contentsOf: markerURL, encoding: .utf8) {
                AppLogger.shared.warn("Unclean shutdown detected! Previous session marker found:\n\(previousContent.trimmingCharacters(in: .whitespacesAndNewlines))", subsystem: "CrashDetector")
            } else {
                AppLogger.shared.warn("Unclean shutdown detected! Found stale .session_marker file from previous run.", subsystem: "CrashDetector")
            }
        }
        
 //Write new session marker
        let sessionInfo = """
        pid: \(ProcessInfo.processInfo.processIdentifier)
        started_at: \(ISO8601DateFormatter().string(from: Date()))
        last_state: initializing
        """
        try? sessionInfo.write(to: markerURL, atomically: true, encoding: .utf8)
        AppLogger.shared.debug("Created session marker for PID \(ProcessInfo.processInfo.processIdentifier)", subsystem: "CrashDetector")
    }
    
 ///Updates the session marker with latest state. Best-effort and now asynchronous
 ///(see queue comment above): if the process is killed before this lands, the crash
 ///report next launch just reflects a slightly older state, which is an acceptable
 ///trade for not blocking every state transition on disk I/O.
    public func updateLastState(_ state: String) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let timestamp = ISO8601DateFormatter().string(from: Date())
        queue.async { [weak self] in
            guard let self = self else { return }
            let sessionInfo = """
            pid: \(pid)
            updated_at: \(timestamp)
            last_state: \(state)
            """
            try? sessionInfo.write(to: self.markerURL, atomically: true, encoding: .utf8)
        }
    }
    
 ///Cleans up the session marker on graceful shutdown.
    public func markCleanShutdown() {
        if fileManager.fileExists(atPath: markerURL.path) {
            try? fileManager.removeItem(at: markerURL)
            AppLogger.shared.info("Clean shutdown marker cleared.", subsystem: "CrashDetector")
        }
    }
}

//MARK: - Persistent Transcript Safety Log
///Every transcription is appended to this log file with timestamps and permissions 0o600.
public final class TranscriptSafetyLog {
    public static let shared = TranscriptSafetyLog()

 ///The transcript safety log's on-disk location. Accessing this (or `.shared`
 ///at all) guarantees the file exists with 0o600 permissions, since `init`
 ///creates or re-enforces that before this property can ever be read -
 ///callers should use this instead of reconstructing the path themselves.
    public var fileURL: URL { logFileURL }

 ///Returns URL to the single rotated backup file (transcripts.log.1).
    public var rotatedFileURL: URL { rotatedLogFileURL }

    private let fileManager = FileManager.default
    private let logFileURL: URL
    private let rotatedLogFileURL: URL
    private let queue = DispatchQueue(label: "com.projectecho.Echo.TranscriptLogQueue", qos: .utility)

    private static let maxLogFileSize: UInt64 = 5 * 1024 * 1024
    internal static var maxFileSizeForTesting: UInt64? = nil
    private var currentFileSize: UInt64 = 0
    private var fileHandle: FileHandle?
    
    internal init(directory: URL? = nil) {
        let logsDir = directory ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ProjectEcho", isDirectory: true)
        try? fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true, attributes: nil)
        self.logFileURL = logsDir.appendingPathComponent("transcripts.log")
        self.rotatedLogFileURL = logsDir.appendingPathComponent("transcripts.log.1")
        
 //Create file with 0o600 permissions if not present
        if !fileManager.fileExists(atPath: logFileURL.path) {
            fileManager.createFile(atPath: logFileURL.path, contents: nil, attributes: [
                .posixPermissions: 0o600
            ])
        } else {
 //Enforce 0o600 permissions
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFileURL.path)
        }
        self.fileHandle = try? FileHandle(forWritingTo: logFileURL)
        self.currentFileSize = self.fileHandle?.seekToEndOfFile() ?? 0
    }

    deinit {
        try? fileHandle?.close()
    }

 ///Must only be called on `queue`. Renames the current log to the single
 ///rotated backup (overwriting any prior one) and starts a fresh, empty file.
    private func rotateLogFileIfNeeded(nextWriteSize: Int) {
        let maxSize = Self.maxFileSizeForTesting ?? Self.maxLogFileSize
        guard currentFileSize + UInt64(nextWriteSize) > maxSize else { return }

        try? fileHandle?.close()
        fileHandle = nil
        _ = try? fileManager.removeItem(at: rotatedLogFileURL)
        let moveSucceeded: Bool
        do {
            try fileManager.moveItem(at: logFileURL, to: rotatedLogFileURL)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rotatedLogFileURL.path)
            moveSucceeded = true
        } catch {
            moveSucceeded = false
        }

        if moveSucceeded {
            fileManager.createFile(atPath: logFileURL.path, contents: nil, attributes: [
                .posixPermissions: 0o600
            ])
            currentFileSize = 0
        }
        fileHandle = try? FileHandle(forWritingTo: logFileURL)
        if !moveSucceeded {
            currentFileSize = fileHandle?.seekToEndOfFile() ?? currentFileSize
        }
    }
    
 ///Appends a transcript entry atomically with size-capped rotation and 0o600 permissions.
    public func append(text: String, mode: String, duration: Double, rtf: Double? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let isoTimestamp = ISO8601DateFormatter().string(from: Date())
            var entry = "------------------------------------------------------------\n"
            entry += "TIMESTAMP: \(isoTimestamp)\n"
            entry += "MODE: \(mode)\n"
            entry += String(format: "AUDIO DURATION: %.2fs\n", duration)
            if let rtf = rtf {
                entry += String(format: "RTF: %.3fx\n", rtf)
            }
            entry += "TRANSCRIPT:\n\(text)\n\n"
            
            guard let data = entry.data(using: .utf8) else { return }

            self.rotateLogFileIfNeeded(nextWriteSize: data.count)

            if self.fileHandle == nil {
                self.fileHandle = try? FileHandle(forWritingTo: self.logFileURL)
            }
            if let handle = self.fileHandle {
                handle.seekToEndOfFile()
                try? handle.write(contentsOf: data)
                self.currentFileSize += UInt64(data.count)
            }
        }
    }

 ///Synchronously flushes queue for unit testing.
    internal func flushQueueForTesting() {
        queue.sync {}
    }
}
