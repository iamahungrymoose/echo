import Foundation
import Compression

///Error types encountered during native zip decompression.
public enum ZipExtractorError: LocalizedError, Sendable {
    case invalidZipData
    case unsupportedCompressionMethod(UInt16)
    case decompressionFailed(String)
    case destinationCreationFailed(String)
    case fileWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidZipData:
            return "The archive does not contain a valid ZIP header."
        case .unsupportedCompressionMethod(let method):
            return "ZIP compression method \(method) is not supported (only Store=0 and Deflate=8 are supported)."
        case .decompressionFailed(let file):
            return "Failed to decompress entry '\(file)'."
        case .destinationCreationFailed(let path):
            return "Could not create target directory at path '\(path)'."
        case .fileWriteFailed(let file):
            return "Could not write extracted file '\(file)' to disk."
        }
    }
}

///Native in-process ZIP archive extractor using Apple Compression framework.
///Runs entirely in memory without spawning subprocesses or third-party dependencies.
public enum ZipExtractor {

 ///Extracts a ZIP file at `zipURL` into the `destinationDir`.
    public static func extract(zipURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: zipURL)
        try extract(data: data, to: destinationDir)
    }

 ///Extracts ZIP archive raw bytes into the `destinationDir`.
    public static func extract(data: Data, to destinationDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let totalCount = data.count
        guard totalCount >= 30 else {
            throw ZipExtractorError.invalidZipData
        }

        var offset = 0
        var filesExtracted = 0

        while offset + 30 <= totalCount {
            let sig = data.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.load(as: UInt32.self) }
 //Local file header signature: 0x04034b50 ("PK\x03\x04")
            if sig == 0x02014b50 || sig == 0x06054b50 {
 //Reached central directory or end of archive
                break
            }
            guard sig == 0x04034b50 else {
                throw ZipExtractorError.invalidZipData
            }

            let method = data.subdata(in: offset + 8..<offset + 10).withUnsafeBytes { $0.load(as: UInt16.self) }
            let compSize = Int(data.subdata(in: offset + 18..<offset + 22).withUnsafeBytes { $0.load(as: UInt32.self) })
            let uncompSize = Int(data.subdata(in: offset + 22..<offset + 26).withUnsafeBytes { $0.load(as: UInt32.self) })
            let nameLen = Int(data.subdata(in: offset + 26..<offset + 28).withUnsafeBytes { $0.load(as: UInt16.self) })
            let extraLen = Int(data.subdata(in: offset + 28..<offset + 30).withUnsafeBytes { $0.load(as: UInt16.self) })

            let nameStart = offset + 30
            guard nameStart + nameLen <= totalCount else {
                throw ZipExtractorError.invalidZipData
            }

            let nameData = data.subdata(in: nameStart..<nameStart + nameLen)
            guard let relativePath = String(data: nameData, encoding: .utf8) else {
                throw ZipExtractorError.invalidZipData
            }

 //Defense-in-depth: sanitize entry paths against zip-slip and directory traversal
            guard !relativePath.hasPrefix("/"), !relativePath.hasPrefix("\\") else {
                throw ZipExtractorError.invalidZipData
            }
            let pathComponents = (relativePath as NSString).pathComponents
            guard !pathComponents.contains("..") else {
                throw ZipExtractorError.invalidZipData
            }

            let dataStart = nameStart + nameLen + extraLen
            let dataEnd = dataStart + compSize
            guard dataEnd <= totalCount else {
                throw ZipExtractorError.invalidZipData
            }

            let targetURL = destinationDir.appendingPathComponent(relativePath)
            let standardizedDest = destinationDir.standardizedFileURL.path
            let standardizedTarget = targetURL.standardizedFileURL.path
            guard standardizedTarget == standardizedDest || standardizedTarget.hasPrefix(standardizedDest + "/") else {
                throw ZipExtractorError.invalidZipData
            }

            if relativePath.hasSuffix("/") {
 //Directory entry
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            } else {
 //File entry
                let parentDir = targetURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

                if uncompSize == 0 {
 //Empty file
                    try Data().write(to: targetURL)
                } else if method == 0 {
 //Stored (uncompressed)
                    let fileBytes = data.subdata(in: dataStart..<dataEnd)
                    try fileBytes.write(to: targetURL)
                } else if method == 8 {
 //Deflated: decompress via Apple Compression (COMPRESSION_ZLIB)
                    var uncompressedBuf = [UInt8](repeating: 0, count: uncompSize)
                    let decompressedCount = data.subdata(in: dataStart..<dataEnd).withUnsafeBytes { rawSource in
                        compression_decode_buffer(
                            &uncompressedBuf,
                            uncompSize,
                            rawSource.bindMemory(to: UInt8.self).baseAddress!,
                            compSize,
                            nil,
                            COMPRESSION_ZLIB
                        )
                    }

                    guard decompressedCount == uncompSize else {
                        throw ZipExtractorError.decompressionFailed(relativePath)
                    }

                    let fileBytes = Data(uncompressedBuf)
                    try fileBytes.write(to: targetURL)
                } else {
                    throw ZipExtractorError.unsupportedCompressionMethod(method)
                }
            }

            filesExtracted += 1
            offset = dataEnd
        }

        guard filesExtracted > 0 else {
            throw ZipExtractorError.invalidZipData
        }
    }
}
