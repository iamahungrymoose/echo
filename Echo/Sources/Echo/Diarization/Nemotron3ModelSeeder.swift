import Foundation
import CoreML
import FluidAudio

///Handles discovery and verification of Nemotron 3 Diarization model assets.
///In production, models load in-place directly from the read-only application bundle
///(`Echo.app/Contents/Resources/Models/nemotron-3-diarization/`).
///In dev/test environments, models load directly from the FluidAudio cache directory in-place.
public struct Nemotron3ModelSeeder: Sendable {
    public static let weightsVersion = "ga-2026-09-23"
    public static let weightsVersionFile = ".fluidaudio-nemotron3-weights"
    public static let silenceEmbeddingFileName = "learnable_sil_emb.bin"
    public static let preEncodeProjectionFileName = "pre_encode_proj_t.bin"

 ///Read-only source directory inside the signed application bundle, if available.
    public static var bundledDirectory: URL? {
        guard let resourceURL = Bundle.main.resourceURL else { return nil }
        let bundled = resourceURL.appendingPathComponent("Models/nemotron-3-diarization", isDirectory: true)
        return FileManager.default.fileExists(atPath: bundled.path) ? bundled : nil
    }

 ///Directory where FluidAudio CLI or benchmarks have cached weights.
    public static var fluidAudioCacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSString(string: "~/Library/Application Support").expandingTildeInPath)
        return base.appendingPathComponent("FluidAudio/Models/nemotron-3-diarization", isDirectory: true)
    }

 ///Validates whether a target directory contains valid, complete, and uncorrupted Nemotron 3 assets.
 ///Supports both the flat bundled layout (`.fluidaudio-nemotron3-weights` + model at root)
 ///and FluidAudio's Hugging Face cache layout (`<hubSubdirectory>/<modelFileName>`).
    public static func isDirectoryValid(_ directory: URL, config: Nemotron3Config = .offline) -> Bool {
        let fm = FileManager.default
        let silURL = directory.appendingPathComponent(silenceEmbeddingFileName)
        guard fm.fileExists(atPath: silURL.path) else { return false }

        if config.splitGraph {
            let projURL = directory.appendingPathComponent(preEncodeProjectionFileName)
            guard fm.fileExists(atPath: projURL.path) else { return false }
        }

 //Layout A: flat bundled directory with explicit weightsVersion marker
        let markerURL = directory.appendingPathComponent(weightsVersionFile)
        if fm.fileExists(atPath: markerURL.path),
           let cachedVersion = try? String(contentsOf: markerURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           cachedVersion == weightsVersion {
            let flatModelURL = directory.appendingPathComponent(config.modelFileName)
            if fm.fileExists(atPath: flatModelURL.path) {
                return true
            }
        }

 //Layout B: FluidAudio Hugging Face hub cache (<hubSubdirectory>/<modelFileName>)
        let hubModelURL = directory
            .appendingPathComponent(config.hubSubdirectory, isDirectory: true)
            .appendingPathComponent(config.modelFileName, isDirectory: true)
        return fm.fileExists(atPath: hubModelURL.path)
    }

 ///Locates model assets from bundle, custom directory, or FluidAudio cache,
 ///and returns the local directory ready for CoreML loading.
    public static func prepareModelsDirectory(
        customDirectory: URL? = nil,
        config: Nemotron3Config = .offline
    ) throws -> URL {
 //1. If custom directory was explicitly provided, use it if valid, or fail closed if invalid.
        if let custom = customDirectory {
            if isDirectoryValid(custom, config: config) {
                return custom
            }
            throw Nemotron3Error.modelLoadFailed(
                "Explicitly provided custom directory at '\(custom.path)' does not contain valid Nemotron 3 assets."
            )
        }

 //2. Priority A (Application Bundle): If bundled directory is present, use it in-place
 //and fail closed if corrupted.
        if let bundleDir = bundledDirectory {
            if isDirectoryValid(bundleDir, config: config) {
                return bundleDir
            }
            throw Nemotron3Error.modelLoadFailed(
                "Bundled Nemotron 3 models inside application bundle at '\(bundleDir.path)' are missing or corrupted. Expected version: \(weightsVersion)"
            )
        }

 //3. Priority B (FluidAudio Cache): Check ~/Library/Application Support/FluidAudio/Models/nemotron-3-diarization.
        let devCache = fluidAudioCacheDirectory
        if isDirectoryValid(devCache, config: config) {
            return devCache
        }

        throw Nemotron3Error.modelLoadFailed(
            "Cannot find valid Nemotron 3 models in bundle or cache (\(devCache.path))."
        )
    }

 ///Ensures Nemotron 3 diarization weights are available locally, downloading them from Hugging Face
 ///via FluidAudio into `fluidAudioCacheDirectory` if not already bundled or cached.
    @discardableResult
    public static func downloadIfNeeded(config: Nemotron3Config = .offline) async throws -> URL {
        if let existing = try? prepareModelsDirectory(config: config) {
            return existing
        }
        _ = try await Nemotron3Models.loadFromHuggingFace(config: config)
        return fluidAudioCacheDirectory
    }
}
