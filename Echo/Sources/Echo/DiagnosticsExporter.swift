import Foundation
import AppKit

///Bundles what's needed to debug a crash into one zip a non-technical person can
///email, without any telemetry and without ever including dictated content.
///
///Deliberately excludes transcripts.log, Live-Session-*.md files, and Recordings/
///audio archives (the places dictated text and spoken voice audio live) - see
///design history and Two sources cover "was it crashing/mid-dictation" without
///needing the text or audio itself:
///- activity.log: state transitions, timing, word counts - not transcript text
///.
///-.session_marker: last known state (idle/recording/transcribing/streaming) at time of
///an unclean shutdown, written by CrashDetector.
///Actual crash backtraces come from macOS's own crash reporter
///(~/Library/Logs/DiagnosticReports/Echo-*.ips) - Echo doesn't generate these
///itself, it just finds and includes the most recent ones.
public enum DiagnosticsExporter {
    public enum ExportError: LocalizedError {
        case nothingToExport
        case zipFailed(String)

        public var errorDescription: String? {
            switch self {
            case .nothingToExport:
                return "No activity log or crash reports were found to export."
            case .zipFailed(let detail):
                return "Failed to create the diagnostics zip: \(detail)"
            }
        }
    }

 ///Builds the bundle and writes it to ~/Desktop/Echo-Diagnostics-<timestamp>.zip.
 ///Returns the zip's URL on success.
    public static func export() throws -> URL {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        let stagingDir = fm.temporaryDirectory.appendingPathComponent("EchoDiagnostics-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        var includedAnything = false

 //1. activity.log (state/timing only - see the removing verbatim
 //transcribed text from it, same date as this file).
        let activityLogURL = home.appendingPathComponent("Library/Logs/ProjectEcho/activity.log")
        if fm.fileExists(atPath: activityLogURL.path) {
            try? fm.copyItem(at: activityLogURL, to: stagingDir.appendingPathComponent("activity.log"))
            includedAnything = true
        }
 //1b. activity.log.1 - the single rotated backup AppLogger keeps once the
 //live log passes its 5MB cap (see Diagnostics.swift). If a rotation happened
 //shortly before whatever's being debugged, the relevant history can be split
 //across both files, so grab it too when present.
        let rotatedActivityLogURL = home.appendingPathComponent("Library/Logs/ProjectEcho/activity.log.1")
        if fm.fileExists(atPath: rotatedActivityLogURL.path) {
            try? fm.copyItem(at: rotatedActivityLogURL, to: stagingDir.appendingPathComponent("activity.log.1"))
            includedAnything = true
        }

 //2..session_marker (last known state before an unclean shutdown, if any -
 //no dictated content, just e.g. "last_state: recording").
        let markerURL = home.appendingPathComponent("Library/Application Support/ProjectEcho/.session_marker")
        if fm.fileExists(atPath: markerURL.path) {
            try? fm.copyItem(at: markerURL, to: stagingDir.appendingPathComponent("session_marker.txt"))
            includedAnything = true
        }

 //3. Most recent macOS crash reports for Echo, if any exist. Newer macOS
 //versions write ".ips", older ones ".crash" - include both.
        let diagnosticReportsDir = home.appendingPathComponent("Library/Logs/DiagnosticReports")
        if let entries = try? fm.contentsOfDirectory(at: diagnosticReportsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let echoCrashes = entries
                .filter { $0.lastPathComponent.hasPrefix("Echo-") && ($0.pathExtension == "ips" || $0.pathExtension == "crash") }
                .sorted { lhs, rhs in
                    let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return lDate > rDate
                }
                .prefix(3) // most recent few - old crashes from a fixed bug just add noise

            for crashURL in echoCrashes {
                try? fm.copyItem(at: crashURL, to: stagingDir.appendingPathComponent(crashURL.lastPathComponent))
                includedAnything = true
            }
        }

        guard includedAnything else {
            throw ExportError.nothingToExport
        }

 //4. A short README so author knows what he's looking at, and so the person
 //sending it can see for themselves that no dictated text is included.
        let readme = """
        Echo Diagnostics Export
        Generated: \(ISO8601DateFormatter().string(from: Date()))

        Contents:
        - activity.log (+ activity.log.1, if present): app state transitions, timing,
          word counts. No dictated text. Capped at 5MB with one rotated backup.
        - session_marker.txt: last known state before an unclean shutdown (if any).
        - Echo-*.ips / .crash: macOS's own crash reports, if Echo has crashed recently.

        Deliberately NOT included: transcripts.log, Live-Session-*.md, and Recordings/
        audio archives (the files containing your dictated words and voice audio). If your issue
        needs that for context, attach it separately and say so - it isn't bundled automatically.
        """
        try? readme.write(to: stagingDir.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)

 //5. Zip in-process via NSFileCoordinator(.forUploading) to avoid shell execution
 //and land it on the Desktop, matching this app's existing "reveal in Finder" pattern
 //(revealModelDirectory, openActivityLog, etc.) rather than a save panel.
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destinationURL = home.appendingPathComponent("Desktop/Echo-Diagnostics-\(timestamp).zip")

        let coordinator = NSFileCoordinator()
        var coordinatorError: NSError?
        var zipError: Error?

        coordinator.coordinate(readingItemAt: stagingDir, options: .forUploading, error: &coordinatorError) { zipURL in
            do {
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }
                try fm.copyItem(at: zipURL, to: destinationURL)
            } catch {
                zipError = error
            }
        }

        if let error = coordinatorError {
            throw ExportError.zipFailed(error.localizedDescription)
        }
        if let error = zipError {
            throw ExportError.zipFailed(error.localizedDescription)
        }

        return destinationURL
    }
}
