import Foundation
import CryptoKit

///Downloads a whisper.cpp `ggml` model file in-app, from the same Hugging Face
///location README.md's manual `curl` instructions already point at
///(https://huggingface.co/ggerganov/whisper.cpp/resolve/main/<filename>), so the
///in-app path and the documented manual path always agree on where a model comes
///from.
///
///This is a backstop, not the only way to get a model onto disk: a model dropped
///into the whisper-models folder by hand (via the manual `curl`/browser download
///this class falls back to on failure) is picked up the same way - see
///`AppState.refreshModelAvailability` and `PreferencesWindowController`.
@MainActor
public final class ModelDownloader: ObservableObject {
    public static let shared = ModelDownloader()

 ///Cache directory for persisting download resume checkpoints across app runs or interruptions.
    nonisolated(unsafe) public static var cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSString(string: "~/Library/Caches").expandingTildeInPath)
        return base.appendingPathComponent("ProjectEcho/Downloads", isDirectory: true)
    }()

 ///The destination path (e.g. "~/.config/whisper-models/ggml-small.bin",
 ///tilde un-expanded, matching AppConfig.modelPath's convention) currently
 ///downloading, or nil if nothing is in progress.
    @Published public private(set) var downloadingPath: String?
 ///The dropdown label (e.g. "Whisper Large Turbo - Korean") the in-progress
 ///download was started for. several PreferencesView
 ///model options can share the same `downloadingPath` (one weights file backing
 ///multiple language presets, added in 346436b) - looking the label back up by
 ///path alone (`modelOptions.first(where: { $0.1 == downloadingPath })`) always
 ///resolved to whichever option happened to be listed first, so the progress row
 ///could show e.g. "Downloading...- Auto Detect..." while actually downloading
 ///for the "- Korean" selection. Storing the exact label the caller requested
 ///removes the ambiguity instead of trying to reverse it from the path.
    @Published public private(set) var downloadingLabel: String?
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var isResumed: Bool = false
    @Published public private(set) var currentFilename: String?

    public var session: URLSession = .shared

    private var downloadTask: URLSessionDownloadTask?
    private var progressObservation: NSKeyValueObservation?

    public init() {}

    public var isDownloading: Bool { downloadingPath != nil }

 ///URL for the resume data file associated with a model filename.
    nonisolated public static func resumeDataURL(for filename: String) -> URL {
        cacheDirectory.appendingPathComponent("resume_\(filename).data")
    }

 ///Saves resume data to disk with 0600 permissions.
    nonisolated public static func saveResumeData(_ data: Data, for filename: String) {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let url = resumeDataURL(for: filename)
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            AppLogger.shared.info("Saved resume data for '\(filename)' (\(data.count) bytes)", subsystem: "ModelDownloader")
        } catch {
            AppLogger.shared.warn("Failed to persist resume data for '\(filename)': \(error.localizedDescription)", subsystem: "ModelDownloader")
        }
    }

 ///Loads persisted resume data from disk if present.
    nonisolated public static func loadResumeData(for filename: String) -> Data? {
        let url = resumeDataURL(for: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try Data(contentsOf: url)
        } catch {
            AppLogger.shared.warn("Failed to read resume data for '\(filename)': \(error.localizedDescription)", subsystem: "ModelDownloader")
            return nil
        }
    }

 ///Clears any persisted resume data for the specified model filename.
    nonisolated public static func clearResumeData(for filename: String) {
        let url = resumeDataURL(for: filename)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
            AppLogger.shared.info("Cleared resume data for '\(filename)'", subsystem: "ModelDownloader")
        }
    }

 ///Validates that resume data is a parseable property list dictionary expected by CFNetwork.
    nonisolated public static func isValidResumeData(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return false
        }
        return plist["NSURLSessionDownloadURL"] != nil
    }

 ///Checks whether valid resume data exists on disk for a model filename.
    nonisolated public static func hasResumeData(for filename: String) -> Bool {
        guard let data = loadResumeData(for: filename) else { return false }
        return isValidResumeData(data)
    }

 ///Hugging Face page a person can use to download a model by hand, matching the
 ///exact filename this class would otherwise fetch automatically. Used both as
 ///the "download manually" fallback and from the "how do I get a model" help
 ///text.
    nonisolated public static func manualDownloadURL(filename: String) -> URL {
        if filename.contains("kotoba") {
            return URL(string: "https://huggingface.co/kotoba-tech/kotoba-whisper-v2.0-ggml/resolve/main/\(filename)")!
        }
        return URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(filename)")!
    }

 ///SHA-256 of each model file's actual LFS blob, confirmed against the Git LFS
 ///pointer file at <repo>/raw/main/<filename> ("oid sha256:" line) on 2026-09-11
 ///- the same value Hugging Face itself uses to validate the upload, so this is
 ///the authoritative hash, not a locally-computed guess. A filename with no entry
 ///here just skips verification (logged as a warning in download(...)) rather
 ///than failing closed - a missing table entry for some future model shouldn't
 ///be able to brick a legitimate download.
    nonisolated static let knownSHA256: [String: String] = [
        "ggml-large-v3-turbo.bin": "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
        "ggml-large-v3.bin": "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2",
        "ggml-medium.en.bin": "cc37e93478338ec7700281a7ac30a10128929eb8f427dda2e865faa8f6da4356",
        "ggml-small.en.bin": "c6138d6d58ecc8322097e0f987c32f1be8bb0a18532a3f88f734d1bbf9c41e5d",
        "ggml-base.en.bin": "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002",
        "ggml-medium.bin": "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208",
        "ggml-small.bin": "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
        "ggml-kotoba-whisper-v2.0.bin": "eff70a8a236e731abba774ba71e1f6d0fce53302137208c32207e694e0bf4546",
 //Core ML compiled encoder bundles:
        "ggml-large-v3-turbo-encoder.mlmodelc.zip": "84bedfe895bd7b5de6e8e89a0803dfc5addf8c0c5bc4c937451716bf7cf7988a",
        "ggml-large-v3-encoder.mlmodelc.zip": "47837be7594a29429ec08620043390c4d6d467f8bd362df09e9390ace76a55a4",
        "ggml-medium.en-encoder.mlmodelc.zip": "cdc44fee3c62b5743913e3147ed75f4e8ecfb52dd7a0f0f7387094b406ff0ee6",
        "ggml-medium-encoder.mlmodelc.zip": "79b0b8d436d47d3f24dd3afc91f19447dd686a4f37521b2f6d9c30a642133fbd",
        "ggml-small.en-encoder.mlmodelc.zip": "b2ef1c506378b825b4b4341979a93e1656b5d6c129f17114cfb8fb78aabc2f89",
        "ggml-small-encoder.mlmodelc.zip": "de43fb9fed471e95c19e60ae67575c2bf09e8fb607016da171b06ddad313988b",
        "ggml-base.en-encoder.mlmodelc.zip": "8cf860309e2449e2bdc8be834cf838ab2565747ecc8c0ef914ef5975115e192b",
        "ggml-base-encoder.mlmodelc.zip": "7e6ab77041942572f239b5b602f8aaa1c3ed29d73e3d8f20abea03a773541089",
    ]

 ///Checks whether a Core ML encoder is available in the catalog for a given model filename.
    nonisolated public static func hasCoreMLEncoder(for filename: String) -> Bool {
        if filename.contains("kotoba") { return false }
        let encoderName = encoderZipFilename(for: filename)
        return knownSHA256[encoderName] != nil
    }

 ///Converts a model weights filename (e.g. "ggml-large-v3-turbo.bin") into its encoder zip filename.
    nonisolated public static func encoderZipFilename(for filename: String) -> String {
        let base = filename.replacingOccurrences(of: ".bin", with: "")
        return "\(base)-encoder.mlmodelc.zip"
    }

 ///Returns true if the compiled Core ML encoder folder exists on disk alongside the model.
    nonisolated public static func isCoreMLEncoderInstalled(for modelPath: String) -> Bool {
        let expanded = NSString(string: modelPath).expandingTildeInPath
        let encoderPath = expanded.replacingOccurrences(of: ".bin", with: "-encoder.mlmodelc")
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: encoderPath, isDirectory: &isDir) && isDir.boolValue
    }



 ///Streams the file in 4MB chunks rather than `Data(contentsOf:)`-ing the whole
 ///thing into memory at once - these are 500MB-1.6GB weights files. `nonisolated`
 ///so it can run inside a detached the main actor (see download(...)) -
 ///hashing a GB-scale file takes real CPU time and has no business blocking the
 ///UI thread the way the rest of this MainActor class deliberately does not.
    nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct FileIntegrityCacheKey: Hashable {
        let path: String
        let fileSize: UInt64
        let mtime: TimeInterval
    }
    nonisolated private static let integrityCacheLock = NSLock()
    nonisolated(unsafe) private static var integrityVerificationCache: [FileIntegrityCacheKey: Bool] = [:]

 ///Records that a local file is verified (e.g. immediately after a completed download that passed SHA-256).
    nonisolated public static func recordVerifiedLocalFile(at fileURL: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = FileIntegrityCacheKey(path: fileURL.path, fileSize: size, mtime: mtime)
        integrityCacheLock.lock()
        integrityVerificationCache[key] = true
        integrityCacheLock.unlock()
    }

 ///Checks if a file is already verified in the integrity cache.
    nonisolated public static func isCachedAsVerified(at fileURL: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return false }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = FileIntegrityCacheKey(path: fileURL.path, fileSize: size, mtime: mtime)
        integrityCacheLock.lock()
        defer { integrityCacheLock.unlock() }
        return integrityVerificationCache[key] == true
    }

 ///Verifies that a local model file passes SHA-256 integrity verification, consulting and updating the in-memory cache.
    nonisolated public static func cachedVerifyLocalFile(at fileURL: URL, expectedFilename: String? = nil) throws -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
            return false
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = FileIntegrityCacheKey(path: fileURL.path, fileSize: size, mtime: mtime)

        integrityCacheLock.lock()
        if let cached = integrityVerificationCache[key] {
            integrityCacheLock.unlock()
            return cached
        }
        integrityCacheLock.unlock()

        let valid = try verifyLocalFile(at: fileURL, expectedFilename: expectedFilename)

        integrityCacheLock.lock()
        integrityVerificationCache[key] = valid
        integrityCacheLock.unlock()
        return valid
    }

 ///Verifies that a local model file passes SHA-256 integrity verification against known hashes.
 ///If no known hash exists for the filename, returns true (skips verification per project policy).
    nonisolated public static func verifyLocalFile(at fileURL: URL, expectedFilename: String? = nil) throws -> Bool {
        let filename = expectedFilename ?? fileURL.lastPathComponent
        guard let expectedHash = knownSHA256[filename] else {
            return true
        }
        let actualHash = try sha256Hex(of: fileURL)
        return actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame
    }

 ///Downloads `filename` (e.g. "ggml-small.bin") to `destinationPath` (tilde
 ///un-expanded). Checks for existing resume data and continues previous downloads
 ///when available. Calls `completion` on the main actor with `true` on success,
 ///`false` on failure (in which case `lastErrorMessage` is set and the caller
 ///should offer the manual-download fallback).
    public func download(filename: String, to destinationPath: String, label: String, completion: @escaping (Bool) -> Void) {
        guard !isDownloading else { return }

        let url = ModelDownloader.manualDownloadURL(filename: filename)
        let resolvedDestination = NSString(string: destinationPath).expandingTildeInPath

        lastErrorMessage = nil
        progress = 0
        downloadingPath = destinationPath
        downloadingLabel = label
        currentFilename = filename

        var existingResumeData: Data? = nil
        if let cachedData = ModelDownloader.loadResumeData(for: filename) {
            if ModelDownloader.isValidResumeData(cachedData) {
                existingResumeData = cachedData
            } else {
                AppLogger.shared.warn("Corrupted or unparseable resume checkpoint for '\(filename)' - purging and falling back to fresh download", subsystem: "ModelDownloader")
                ModelDownloader.clearResumeData(for: filename)
            }
        }
        let resuming = (existingResumeData != nil)
        isResumed = resuming

        let task: URLSessionDownloadTask
        if let existingResumeData {
            AppLogger.shared.info("Resuming in-app download of '\(filename)' from saved checkpoint (\(existingResumeData.count) bytes)", subsystem: "ModelDownloader")
            task = session.downloadTask(withResumeData: existingResumeData) { [weak self] tempURL, response, error in
                self?.handleDownloadCompletion(
                    filename: filename,
                    resolvedDestination: resolvedDestination,
                    resuming: resuming,
                    tempURL: tempURL,
                    response: response,
                    error: error,
                    completion: completion
                )
            }
        } else {
            AppLogger.shared.info("Starting fresh in-app download of '\(filename)' from \(url.absoluteString)", subsystem: "ModelDownloader")
            task = session.downloadTask(with: url) { [weak self] tempURL, response, error in
                self?.handleDownloadCompletion(
                    filename: filename,
                    resolvedDestination: resolvedDestination,
                    resuming: resuming,
                    tempURL: tempURL,
                    response: response,
                    error: error,
                    completion: completion
                )
            }
        }

        progressObservation = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            Task { @MainActor [weak self] in
                self?.progress = progress.fractionCompleted
            }
        }

        downloadTask = task
        task.resume()
    }

    private func handleDownloadCompletion(
        filename: String,
        resolvedDestination: String,
        resuming: Bool,
        tempURL: URL?,
        response: URLResponse?,
        error: Error?,
        completion: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.progressObservation = nil
            self.downloadTask = nil
            self.isResumed = false
            defer {
                self.downloadingPath = nil
                self.downloadingLabel = nil
                self.currentFilename = nil
            }

            if let error {
                let nsError = error as NSError
                if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                    ModelDownloader.saveResumeData(resumeData, for: filename)
                } else if resuming {
                    ModelDownloader.clearResumeData(for: filename)
                }
                self.lastErrorMessage = error.localizedDescription
                AppLogger.shared.error("Model download failed for '\(filename)'", subsystem: "ModelDownloader", error: error)
                completion(false)
                return
            }

            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                if http.statusCode == 416 {
                    ModelDownloader.clearResumeData(for: filename)
                }
                self.lastErrorMessage = "Server returned HTTP \(http.statusCode)."
                AppLogger.shared.error("Model download for '\(filename)' got HTTP \(http.statusCode)", subsystem: "ModelDownloader")
                completion(false)
                return
            }

            guard let tempURL else {
                self.lastErrorMessage = "Download produced no data."
                completion(false)
                return
            }

 //Verify integrity before this file ever reaches the models folder -
 //a corrupted or tampered.bin loaded straight into whisper.cpp's C++
 //parser is a much worse failure mode than a download error here.
            if let expectedHash = ModelDownloader.knownSHA256[filename] {
                do {
                    let actualHash = try await Task.detached(priority: .utility) {
                        try ModelDownloader.sha256Hex(of: tempURL)
                    }.value
                    guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                        self.lastErrorMessage = "Downloaded file failed integrity verification (SHA-256 mismatch) - it may be corrupted. Try again, or download manually."
                        AppLogger.shared.error("SHA-256 mismatch for '\(filename)': expected \(expectedHash), got \(actualHash). Discarding download.", subsystem: "ModelDownloader")
                        try? FileManager.default.removeItem(at: tempURL)
                        ModelDownloader.clearResumeData(for: filename)
                        completion(false)
                        return
                    }
                    AppLogger.shared.info("SHA-256 verified for '\(filename)'.", subsystem: "ModelDownloader")
                } catch {
                    self.lastErrorMessage = "Couldn't verify the download's integrity: \(error.localizedDescription)"
                    AppLogger.shared.error("Failed to hash downloaded file '\(filename)' for verification", subsystem: "ModelDownloader", error: error)
                    completion(false)
                    return
                }
            } else {
                AppLogger.shared.warn("No known SHA-256 for '\(filename)' - skipping integrity verification.", subsystem: "ModelDownloader")
            }

            do {
                let fm = FileManager.default
                let destURL = URL(fileURLWithPath: resolvedDestination)
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: resolvedDestination) {
                    try fm.removeItem(atPath: resolvedDestination)
                }
                try fm.moveItem(at: tempURL, to: destURL)
                ModelDownloader.recordVerifiedLocalFile(at: destURL)
                ModelDownloader.clearResumeData(for: filename)
                AppLogger.shared.info("Model '\(filename)' downloaded to \(resolvedDestination)", subsystem: "ModelDownloader")
                completion(true)
            } catch {
                self.lastErrorMessage = error.localizedDescription
                AppLogger.shared.error("Failed to move downloaded model '\(filename)' into place", subsystem: "ModelDownloader", error: error)
                completion(false)
            }
        }
    }

 ///Downloads and extracts the Core ML encoder for modelFilename into destinationFolder (tilde un-expanded).
    public func downloadCoreMLEncoder(for modelFilename: String, to destinationFolder: String, completion: @escaping (Bool) -> Void) {
        guard ModelDownloader.hasCoreMLEncoder(for: modelFilename) else {
            completion(false)
            return
        }
        let zipFilename = ModelDownloader.encoderZipFilename(for: modelFilename)
        let resolvedFolder = NSString(string: destinationFolder).expandingTildeInPath
        let zipDestPath = (resolvedFolder as NSString).appendingPathComponent(zipFilename)

        download(filename: zipFilename, to: zipDestPath, label: "Neural Engine Encoder") { [weak self] success in
            guard success else {
                completion(false)
                return
            }
            Task.detached {
                let zipURL = URL(fileURLWithPath: zipDestPath)
                let targetDir = URL(fileURLWithPath: resolvedFolder)
                do {
                    try ZipExtractor.extract(zipURL: zipURL, to: targetDir)
                    try? FileManager.default.removeItem(at: zipURL)
                    AppLogger.shared.info("Core ML encoder '\(zipFilename)' successfully extracted to \(resolvedFolder)", subsystem: "ModelDownloader")
                    await MainActor.run {
                        completion(true)
                    }
                } catch {
                    AppLogger.shared.error("Failed to extract Core ML encoder '\(zipFilename)': \(error.localizedDescription)", subsystem: "ModelDownloader", error: error)
                    try? FileManager.default.removeItem(at: zipURL)
                    await MainActor.run {
                        self?.lastErrorMessage = "Failed to decompress Core ML encoder: \(error.localizedDescription)"
                        completion(false)
                    }
                }
            }
        }
    }

 ///Cancels active download. If `purgeResumeData` is false (default), captures and
 ///persists resume data to disk so downloading can resume later.
 ///If `synchronousWaitTimeout` is greater than 0, blocks up to that duration for
 ///URLSession to produce and persist the resume checkpoint before returning (useful during app quit).
    public func cancelDownload(purgeResumeData: Bool = false, synchronousWaitTimeout: TimeInterval = 0) {
        guard let task = downloadTask else {
            downloadingPath = nil
            downloadingLabel = nil
            currentFilename = nil
            isResumed = false
            return
        }
        let filename = currentFilename
        if purgeResumeData {
            if let filename {
                ModelDownloader.clearResumeData(for: filename)
            }
            task.cancel()
        } else {
            let semaphore = DispatchSemaphore(value: 0)
            task.cancel(byProducingResumeData: { data in
                if let data, let filename {
                    ModelDownloader.saveResumeData(data, for: filename)
                }
                semaphore.signal()
            })
            if synchronousWaitTimeout > 0 {
                _ = semaphore.wait(timeout: .now() + synchronousWaitTimeout)
            }
        }
        downloadTask = nil
        progressObservation = nil
        downloadingPath = nil
        downloadingLabel = nil
        currentFilename = nil
        isResumed = false
    }
}
