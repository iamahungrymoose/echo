import Foundation

///Pure, testable model representing the prerequisite readiness state for completing Echo onboarding.
///Verifies that all essential requirements (model integrity, microphone permission,
///bundled Nemotron diarizer assets, and loaded engine) are satisfied.
public struct OnboardingReadiness: Equatable, Sendable {
    public var isWhisperModelValid: Bool
    public var isMicrophoneGranted: Bool
    public var isAccessibilityGranted: Bool
    public var isNemotronBundledValid: Bool
    public var isEngineLoaded: Bool

    public init(
        isWhisperModelValid: Bool = false,
        isMicrophoneGranted: Bool = false,
        isAccessibilityGranted: Bool = false,
        isNemotronBundledValid: Bool = false,
        isEngineLoaded: Bool = false
    ) {
        self.isWhisperModelValid = isWhisperModelValid
        self.isMicrophoneGranted = isMicrophoneGranted
        self.isAccessibilityGranted = isAccessibilityGranted
        self.isNemotronBundledValid = isNemotronBundledValid
        self.isEngineLoaded = isEngineLoaded
    }

 ///Whether all mandatory prerequisites are satisfied to complete onboarding.
 ///Microphone, valid Whisper model, and a successfully loaded engine are required.
 ///Accessibility (cursor paste) and Nemotron diarizer weights (optional Meeting Mode speaker labeling)
 ///are displayed in the checklist without blocking setup completion on source builds.
    public var isReadyToComplete: Bool {
        return isWhisperModelValid && isMicrophoneGranted && isEngineLoaded
    }

 ///Evaluates readiness by invoking injected check functions, making this 100% testable without hardware.
    public static func evaluate(
        modelPath: String,
        checkModelFile: (String) -> Bool = { path in
            let expanded = NSString(string: path).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else { return false }
            let url = URL(fileURLWithPath: expanded)
            return (try? ModelDownloader.verifyLocalFile(at: url)) ?? false
        },
        checkMicrophone: () -> Bool = { AudioCapture.checkMicrophonePermission() },
        checkAccessibility: () -> Bool = { TextInsertion.checkAccessibilityPermission(prompt: false) },
        checkNemotron: () -> Bool = {
            if let bundle = Nemotron3ModelSeeder.bundledDirectory {
                return Nemotron3ModelSeeder.isDirectoryValid(bundle)
            }
            return Nemotron3ModelSeeder.isDirectoryValid(Nemotron3ModelSeeder.fluidAudioCacheDirectory)
        },
        checkEngine: () -> Bool = { DictationStateMachine.shared.isEngineLoaded }
    ) -> OnboardingReadiness {
        return OnboardingReadiness(
            isWhisperModelValid: checkModelFile(modelPath),
            isMicrophoneGranted: checkMicrophone(),
            isAccessibilityGranted: checkAccessibility(),
            isNemotronBundledValid: checkNemotron(),
            isEngineLoaded: checkEngine()
        )
    }
}
