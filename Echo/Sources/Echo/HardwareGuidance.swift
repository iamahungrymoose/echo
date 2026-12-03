import Foundation

///Provides memory tier evaluation and advisory hardware guidance for Whisper model selection.
public enum MemoryTier: String, Sendable, CaseIterable, Equatable {
    case eightGigabytes = "8 GB"
    case twelveGigabytes = "12 GB"
    case sixteenPlusGigabytes = "16+ GB"
}

public struct HardwareGuidance: Sendable {
    public static var physicalMemoryBytes: UInt64 {
        ProcessInfo.processInfo.physicalMemory
    }

    public static var physicalMemoryGB: Int {
        Int(round(Double(physicalMemoryBytes) / (1024.0 * 1024.0 * 1024.0)))
    }

 ///Evaluates memory tier based on byte count:
 ///- <= 9 GB: 8 GB tier
 ///- 10 to 15 GB: 12 GB tier
 ///- >= 16 GB: 16+ GB tier
    public static func tier(forBytes bytes: UInt64) -> MemoryTier {
        let gigabytes = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gigabytes <= 9.0 {
            return .eightGigabytes
        } else if gigabytes <= 15.0 {
            return .twelveGigabytes
        } else {
            return .sixteenPlusGigabytes
        }
    }

    public static var currentMemoryTier: MemoryTier {
        tier(forBytes: physicalMemoryBytes)
    }

 ///Non-intrusive advisory notice tailored to the host machine's unified RAM.
    public static var modelGuidanceNotice: String {
        switch currentMemoryTier {
        case .eightGigabytes:
            return "On 8 GB systems, Whisper Base or Small provides instantaneous transcription with minimal memory footprint."
        case .twelveGigabytes:
            return "Your Mac can comfortably run Whisper Small or Medium."
        case .sixteenPlusGigabytes:
            return "Your Mac has ample memory to run Whisper Large Turbo at peak accuracy."
        }
    }

 ///Contextual advice for a specific model filename.
    public static func guidanceForModel(filename: String) -> String? {
        let lower = filename.lowercased()
        if lower.contains("large") {
            if currentMemoryTier == .eightGigabytes {
                return "Large models use ~1.5 GB memory. If you experience memory pressure, consider Whisper Small or Base."
            }
        }
        return nil
    }
}
