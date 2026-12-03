import Foundation
import AppKit
import Carbon

//MARK: - Output Mode Enumeration
public enum OutputMode: String, Codable, Sendable {
    case cursorPaste   = "cursor-paste"
    case clipboardCopy = "clipboard-copy"
    case inboxDump     = "inbox-dump"
}

//MARK: - Output Manager
///Routes transcribed text to its intended target (cursor paste or Obsidian inbox dump)
///and ensures an unlosable record is appended to the 0o600 transcript safety log.
public final class OutputManager {
    public static let shared = OutputManager()
    
    private let fileManager = FileManager.default

 ///Callback invoked when output delivery falls back (e.g. cursor paste falling back to clipboard).
    public var onDeliveryFallback: ((String) -> Void)?
    
    public init() {}
    
 ///Delivers transcribed text based on chosen output mode.
    public func deliver(
        text: String,
        mode: OutputMode,
        duration: Double,
        rtf: Double?,
        config: AppConfig,
        paste: (String) -> Bool = TextInsertion.shared.pasteAtCursor,
        copy: (String) -> Bool = TextInsertion.shared.copyToClipboard,
        isSecureInput: () -> Bool = { IsSecureEventInputEnabled() }
    ) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            AppLogger.shared.warn("Transcription yielded empty text; skipping output delivery.", subsystem: "OutputManager")
            return
        }
        
 //1. Always append to persistent safety log first (FR-27/28)
        TranscriptSafetyLog.shared.append(
            text: trimmedText,
            mode: mode.rawValue,
            duration: duration,
            rtf: rtf
        )
        
 //2. Deliver to target mode
        switch mode {
        case .cursorPaste:
            let pasted = paste(trimmedText)
            if !pasted {
 //Fallback: if cursor paste was blocked (missing accessibility trust,
 //secure input active in password fields, or CGEvent failure), copy text to clipboard
 //and notify the user via HUD toast to prevent silent dictation loss.
                _ = copy(trimmedText)
                AppLogger.shared.warn("Cursor paste failed or secure input active; text copied to clipboard as fallback.", subsystem: "OutputManager")
                if config.soundCuesEnabled {
                    NSSound(named: "Basso")?.play()
                }
                let notice = isSecureInput()
                    ? "Secure input is on, copied to clipboard"
                    : "Copied to clipboard, paste manually"
                onDeliveryFallback?(notice)
            }
            
        case .clipboardCopy:
            _ = copy(trimmedText)
            
        case .inboxDump:
            writeInboxDump(
                text: trimmedText,
                duration: duration,
                config: config
            )
        }
    }
    
 ///Writes machine-parseable markdown note with YAML frontmatter (FR-13)
    private func writeInboxDump(
        text: String,
        duration: Double,
        config: AppConfig
    ) {
        let folderURL = URL(fileURLWithPath: config.resolvedInboxDumpPath, isDirectory: true)
        
        do {
            try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)
        } catch {
            AppLogger.shared.error("Failed to create inbox dump directory at \(folderURL.path)", subsystem: "OutputManager", error: error)
            return
        }
        
        let now = Date()
        let fileDateFormatter = DateFormatter()
 //second-resolution timestamps collide - two dumps
 //finishing within the same wall-clock second (short recordings + the 400ms
 //debounce allow that) would silently overwrite one another via the atomic write
 //below, defeating the whole point of Secondary mode as a queue of individual
 //notes for something else to parse. No data is actually lost (TranscriptSafetyLog
 //above already has every transcript regardless), but the per-dump.md file could
 //vanish. Millisecond resolution makes a same-instant collision effectively
 //impossible for anything triggered by a human hotkey press or the debounce above.
        fileDateFormatter.dateFormat = "yyyyMMdd_HHmmss_SSS"
        fileDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        let fileName = "echo_dump_\(fileDateFormatter.string(from: now)).md"
        let targetFileURL = folderURL.appendingPathComponent(fileName)
        
        let isoTimestamp = ISO8601DateFormatter().string(from: now)
        let modelName = URL(fileURLWithPath: config.resolvedModelPath).deletingPathExtension().lastPathComponent
        
        let markdownContent = """
        ---
        date: \(isoTimestamp)
        source: project-echo
        model: \(modelName)
        duration_seconds: \(String(format: "%.2f", duration))
        mode: inbox-dump
        ---
        
        \(text)
        
        """
        
        do {
            try markdownContent.write(to: targetFileURL, atomically: true, encoding: .utf8)
            AppLogger.shared.info("Successfully wrote inbox dump note: \(targetFileURL.path)", subsystem: "OutputManager")
        } catch {
            AppLogger.shared.error("Failed to write inbox dump note at \(targetFileURL.path)", subsystem: "OutputManager", error: error)
        }
    }
}
