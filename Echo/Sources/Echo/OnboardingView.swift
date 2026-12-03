import SwiftUI
import AppKit

///Multi-step first-run onboarding view for Project Echo.
///Guides users through privacy architecture, required macOS permissions,
///and downloading recommended Whisper model weights with SHA-256 verification.
public struct OnboardingView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var modelDownloader = ModelDownloader.shared
    
    public enum ModelVerificationState: Equatable {
        case unverified
        case verifying
        case verified
        case failed(String)
    }

    @State private var currentStep: Int = 0
    @State private var micGranted: Bool = AudioCapture.checkMicrophonePermission()
    @State private var axGranted: Bool = TextInsertion.checkAccessibilityPermission(prompt: false)
    @State private var selectedModelIndex: Int = 0
    @State private var selectedProfile: SetupProfile = .everydayDictation
    @State private var permissionTimer: Timer?
    @State private var modelVerificationStates: [String: ModelVerificationState] = [:]
    @State private var isDownloadingNemotron: Bool = false
    @State private var nemotronDownloadFailed: Bool = false
    
    var onComplete: () -> Void
    
 //Model presets offered during onboarding
    private let onboardingModels: [(name: String, path: String, lang: String, desc: String, size: String)] = [
        (
            "Whisper Large Turbo: English",
            "~/.config/whisper-models/ggml-large-v3-turbo.bin",
            "en",
            "Fastest, English only.",
            "~1.5 GB"
        ),
        (
            "Whisper Medium: English",
            "~/.config/whisper-models/ggml-medium.en.bin",
            "en",
            "High-accuracy English-only model. Proven desktop baseline.",
            "~1.5 GB"
        ),
        (
            "Whisper Small: English",
            "~/.config/whisper-models/ggml-small.en.bin",
            "en",
            "Balanced accuracy with fast download footprint.",
            "~466 MB"
        ),
        (
            "Whisper Base: English",
            "~/.config/whisper-models/ggml-base.en.bin",
            "en",
            "Lightweight rapid download for quick initial testing.",
            "~142 MB"
        )
    ]
    
    public init(appState: AppState, onComplete: @escaping () -> Void = {}) {
        self.appState = appState
        self.onComplete = onComplete
    }
    
    public var body: some View {
        VStack(spacing: 0) {
 //Step header indicators
            stepIndicatorHeader
                .padding(.top, 16)
                .padding(.horizontal, 24)
            
            Divider()
                .background(EchoTheme.slateLine)
                .padding(.vertical, 10)
            
 //Step Content
            Group {
                switch currentStep {
                case 0:
                    welcomeStep
                case 1:
                    permissionsStep
                case 2:
                    voiceEngineStep
                case 3:
                    setupProfileStep
                default:
                    welcomeStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
            
            Divider()
                .background(EchoTheme.slateLine)
                .padding(.vertical, 8)
            
 //Bottom navigation bar
            navigationFooter
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
        }
        .frame(width: 620, height: 530)
        .background(EchoTheme.slateDeep)
        .onAppear {
            refreshPermissions()
            startPermissionPolling()
            verifyModelFileAsync(path: selectedModel.path)
        }
        .onChange(of: selectedModelIndex) { _, newIdx in
            verifyModelFileAsync(path: onboardingModels[newIdx].path)
        }
        .onChange(of: currentStep) { _, newStep in
            if newStep == 2 || newStep == 3 {
                verifyModelFileAsync(path: selectedModel.path)
                downloadNemotronIfNeeded()
            }
        }
        .onDisappear {
            stopPermissionPolling()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
    }
    
 //MARK: - Step Indicator
    private var stepIndicatorHeader: some View {
        HStack(spacing: 10) {
            stepBadge(step: 0, title: "Welcome")
            lineConnector(active: currentStep >= 1)
            stepBadge(step: 1, title: "Permissions")
            lineConnector(active: currentStep >= 2)
            stepBadge(step: 2, title: "Voice Engine")
            lineConnector(active: currentStep >= 3)
            stepBadge(step: 3, title: "Profile")
        }
    }
    
    private func stepBadge(step: Int, title: String) -> some View {
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(currentStep == step ? EchoTheme.green : (currentStep > step ? EchoTheme.green.opacity(0.3) : Color.white.opacity(0.12)))
                    .frame(width: 22, height: 22)
                
                if currentStep > step {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.onSlate)
                } else {
                    Text("\(step + 1)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(currentStep == step ? EchoTheme.onSlate : EchoTheme.onSlateSecondary)
                }
            }
            
            Text(title)
                .font(.system(size: 11.5, weight: currentStep == step ? .semibold : .regular))
                .foregroundColor(currentStep == step ? EchoTheme.onSlate : EchoTheme.onSlateSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
    
    private func lineConnector(active: Bool) -> some View {
        Rectangle()
            .fill(active ? EchoTheme.green.opacity(0.4) : Color.white.opacity(0.1))
            .frame(height: 2)
            .frame(maxWidth: 32)
    }

 //MARK: - Step 0: Welcome & Privacy
    private var welcomeStep: some View {
        VStack(spacing: 16) {
            Spacer()
            
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(EchoTheme.slate)
                    .frame(width: 64, height: 64)
                    .shadow(color: Color.black.opacity(0.2), radius: 6, x: 0, y: 3)
                
                Image(systemName: "waveform")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundColor(EchoTheme.green)
            }
            
            VStack(spacing: 6) {
                Text("Welcome to Project Echo")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(EchoTheme.onSlate)
                
                Text("Zero-cloud, on-device speech-to-text dictation engineered natively for Apple Silicon Metal GPUs.")
                    .font(.system(size: 12.5))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
            
            VStack(spacing: 10) {
                welcomeFeatureRow(
                    icon: "lock.shield.fill",
                    title: "100% On-Device Privacy",
                    description: "Voice audio never leaves your Mac. Zero cloud telemetry, zero remote tracking."
                )
                welcomeFeatureRow(
                    icon: "bolt.fill",
                    title: "Apple Silicon Speed",
                    description: "Fast and 100% private — runs entirely on your Mac."
                )
                welcomeFeatureRow(
                    icon: "cursorarrow.rays",
                    title: "Universal Cursor Insertion",
                    description: "Press Cmd+Shift+D to dictate anywhere: Obsidian, Slack, Mail, Terminal, or browsers."
                )
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(EchoTheme.slate.opacity(0.6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(EchoTheme.slateLine, lineWidth: 1)
                    )
            )
            
            Spacer()
        }
    }
    
    private func welcomeFeatureRow(icon: String, title: String, description: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(EchoTheme.green)
                .frame(width: 22)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(EchoTheme.onSlate)
                Text(description)
                    .font(.system(size: 11))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }
    
 //MARK: - Step 1: Permissions
    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("System Permissions")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text("macOS requires explicit user permissions for microphone audio capture and cursor text insertion.")
                .font(.system(size: 12))
                .foregroundColor(EchoTheme.onSlateSecondary)
            
 //Microphone Card
            permissionCard(
                icon: "mic.fill",
                title: "Microphone Access",
                description: "Required to record your voice. Processed on-device; briefly cached to an owner-only file during capture, erased once transcription completes.",
                isGranted: micGranted,
                actionTitle: "Grant Access",
                action: {
                    Task {
                        _ = await AudioCapture.requestMicrophonePermission()
                        refreshPermissions()
                    }
                }
            )
            
 //Accessibility Card
            permissionCard(
                icon: "keyboard.fill",
                title: "Accessibility Permission",
                description: axGranted
                    ? "Granted. Transcribed text will paste directly at your active cursor caret."
                    : "Required to simulate Cmd+V and insert transcribed text at your active cursor caret. If Echo was already enabled in System Settings from an earlier build, toggle it off and on again to refresh macOS permissions.",
                isGranted: axGranted,
                actionTitle: "Open Settings",
                action: {
                    _ = TextInsertion.checkAccessibilityPermission(prompt: true)
                    TextInsertion.openAccessibilitySettings()
                    refreshPermissions()
                }
            )
            
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 12))
                    .foregroundColor(EchoTheme.onSlateTertiary)
                Text("Changes in macOS System Settings are automatically detected in real-time.")
                    .font(.system(size: 11))
                    .foregroundColor(EchoTheme.onSlateTertiary)
            }
            .padding(.top, 2)
            
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }
    
    private func permissionCard(
        icon: String,
        title: String,
        description: String,
        isGranted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundColor(isGranted ? EchoTheme.green : EchoTheme.yellow)
                .frame(width: 24)
            
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(EchoTheme.onSlate)
                    
                    permissionBadge(
                        text: isGranted ? "Granted" : "Needs Permission",
                        color: isGranted ? EchoTheme.green : EchoTheme.yellow,
                        background: isGranted ? EchoTheme.greenSoft : Color.yellow.opacity(0.15)
                    )
                }
                
                Text(description)
                    .font(.system(size: 11))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            Spacer()
            
            if !isGranted {
                Button(actionTitle) {
                    action()
                }
                .buttonStyle(EchoActionButtonStyle.green(size: .small))
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(EchoTheme.slate.opacity(0.7))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isGranted ? EchoTheme.green.opacity(0.3) : EchoTheme.slateLine, lineWidth: 1)
                )
        )
    }
    
 //was two near-identical inline badges
 //("Granted" / "Needs Permission") differing only in text/color/background.
    private func permissionBadge(text: String, color: Color, background: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(background)
            .cornerRadius(4)
    }

 //MARK: - Step 2: Voice Engine
    private var voiceEngineStep: some View {
        let selectedModel = onboardingModels[selectedModelIndex]
        let fileExists = doesModelFileExist(path: selectedModel.path)
        let isVerified = isModelFileVerified(path: selectedModel.path)
        let selectedFilename = URL(fileURLWithPath: selectedModel.path).lastPathComponent
        let hasResume = ModelDownloader.hasResumeData(for: selectedFilename)
        let verificationState = modelVerificationStates[selectedModel.path] ?? (isVerified ? .verified : .unverified)
        
        return VStack(alignment: .leading, spacing: 8) {
            Text("Voice Engine Setup")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text("Select an initial Whisper model. Weights download directly from Hugging Face and verify against authoritative SHA-256 hashes.")
                .font(.system(size: 12))
                .foregroundColor(EchoTheme.onSlateSecondary)
            
 //Model selector cards
            VStack(spacing: 6) {
                ForEach(0..<onboardingModels.count, id: \.self) { idx in
                    let item = onboardingModels[idx]
                    let present = doesModelFileExist(path: item.path)
                    let verified = isModelFileVerified(path: item.path)
                    
                    Button(action: {
                        selectedModelIndex = idx
                    }) {
                        HStack(spacing: 10) {
                            Image(systemName: selectedModelIndex == idx ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 13))
                                .foregroundColor(selectedModelIndex == idx ? EchoTheme.green : EchoTheme.onSlateTertiary)
                            
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(item.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(EchoTheme.onSlate)
                                    
                                    if idx == 0 {
                                        Text("Recommended")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundColor(EchoTheme.green)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(EchoTheme.greenSoft)
                                            .cornerRadius(3)
                                    }
                                    
                                    Spacer()
                                    
                                    Text(item.size)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(EchoTheme.onSlateTertiary)
                                    
                                    if present {
                                        if verified {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(EchoTheme.green)
                                                .font(.system(size: 12))
                                        } else {
                                            ProgressView()
                                                .scaleEffect(0.5)
                                                .frame(width: 12, height: 12)
                                        }
                                    }
                                }
                                
                                Text(item.desc)
                                    .font(.system(size: 10.5))
                                    .foregroundColor(EchoTheme.onSlateSecondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(selectedModelIndex == idx ? Color.white.opacity(0.08) : Color.white.opacity(0.03))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(selectedModelIndex == idx ? EchoTheme.green.opacity(0.6) : EchoTheme.slateLine, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            
 //Hardware memory guidance callout (Read-Only System Telemetry Banner)
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(EchoTheme.blueSoft)
                        .frame(width: 24, height: 24)
                    Image(systemName: "memorychip")
                        .font(.system(size: 11))
                        .foregroundColor(EchoTheme.blue)
                }
                
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("SYSTEM DETECTION")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(EchoTheme.blue)
                        Text("•")
                            .font(.system(size: 9))
                            .foregroundColor(EchoTheme.onSlateTertiary)
                        Text("\(HardwareGuidance.physicalMemoryGB) GB (\(HardwareGuidance.currentMemoryTier.rawValue) Tier)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(EchoTheme.onSlate)
                    }
                    Text(HardwareGuidance.modelGuidanceNotice)
                        .font(.system(size: 10.5))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                        .lineLimit(2)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(EchoTheme.blueSoft.opacity(0.35))
            )
            
 //Download Card / Progress
            if modelDownloader.isDownloading {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ProgressView()
                            .scaleEffect(0.6)
                            .frame(width: 14, height: 14)
                        Text(modelDownloader.isResumed
                            ? "Resuming \(modelDownloader.downloadingLabel ?? "model weights")…"
                            : "Downloading \(modelDownloader.downloadingLabel ?? "model weights")…")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(EchoTheme.onSlate)
                        Spacer()
                        Text("\(Int(modelDownloader.progress * 100))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                    }
                    
                    ProgressView(value: modelDownloader.progress)
                        .accentColor(EchoTheme.green)
                    
                    Text("Streaming in 4MB chunks • SHA-256 checksum verified upon completion")
                        .font(.system(size: 10))
                        .foregroundColor(EchoTheme.onSlateTertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate))
            } else if let errorMsg = modelDownloader.lastErrorMessage {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Download Failed")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.errorRed)
                        Text(errorMsg)
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button("Retry Download") {
                        startDownload(selectedModel)
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate.opacity(0.6)))
            } else if !fileExists {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasResume ? "Download Incomplete" : "Weights Not Installed")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.yellow)
                        Text(hasResume
                            ? "A previous download was paused or interrupted. Resume to continue from saved progress."
                            : "Download now (~several minutes depending on your internet connection).")
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                    }
                    Spacer()
                    Button(hasResume ? "Resume Download" : "Download Weights") {
                        startDownload(selectedModel)
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate.opacity(0.6)))
            } else if verificationState == .verifying {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verifying model integrity...")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.yellow)
                        Text("Checking SHA-256 hash in background...")
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate.opacity(0.6)))
            } else if case .failed(let reason) = verificationState {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Integrity Verification Failed")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.errorRed)
                        Text(reason)
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button("Re-download") {
                        startDownload(selectedModel)
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate.opacity(0.6)))
            } else if !isVerified {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                    Text("Verifying model integrity...")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(EchoTheme.onSlate)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate.opacity(0.6)))
                .onAppear {
                    verifyModelFileAsync(path: selectedModel.path)
                }
            } else if appState.isEngineLoaded {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(EchoTheme.green)
                        .font(.system(size: 15))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Model ready")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.onSlate)
                        Text("Model weights verified with SHA-256 and initialized on Metal GPU.")
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.greenSoft))
            } else if let error = appState.engineLoadError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(EchoTheme.errorRed)
                        .font(.system(size: 15))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Engine failed to load: \(error)")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.errorRed)
                        Text("Weights exist but could not be initialized into memory.")
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                    }
                    Spacer()
                    Button("Retry Load") {
                        appState.updateConfig { cfg in
                            cfg.modelPath = selectedModel.path
                            cfg.language = selectedModel.lang
                        }
                        appState.reloadEngine()
                    }
                    .buttonStyle(EchoActionButtonStyle.slate(size: .small))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate))
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(width: 14, height: 14)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Loading engine...")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(EchoTheme.yellow)
                        Text("Model weights verified; initializing WhisperEngine on Metal GPU.")
                            .font(.system(size: 10.5))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(EchoTheme.slate))
                .onAppear {
                    ensureEngineLoadedIfModelPresent()
                }
            }
            
            Spacer()
        }
        .padding(.top, 4)
    }
    
 //MARK: - Step 3: Setup Profile
    private var setupProfileStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose Your Setup Profile")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text("Select how you plan to use Echo. You can customize any of these settings later in Preferences.")
                .font(.system(size: 11.5))
                .foregroundColor(EchoTheme.onSlateSecondary)
                .fixedSize(horizontal: false, vertical: true)
            
            VStack(spacing: 6) {
 //Card 1: Everyday Dictation
                profileCard(
                    profile: .everydayDictation,
                    title: "Everyday Dictation",
                    badge: "Default",
                    headline: "Fast cursor paste for writing & typing",
                    details: "Push-to-talk with global hotkey (Cmd+Shift+D). Speak naturally, text pastes at your cursor. Private microphone input with 5-minute safety cutoff. Cmd+Shift+G starts Meeting Mode.",
                    icon: "doc.text.fill"
                )
                
 //Card 2: Legal & Deposition
                profileCard(
                    profile: .lawyer,
                    title: "Legal & Deposition (\"Lawyer Mode\")",
                    badge: "Retention",
                    headline: "Continuous multi-speaker teleprompter with WAV audio archiving",
                    details: "Real-time Meeting Mode transcription with multi-speaker attribution (Speaker A/B). Automatically saves full session audio to high-fidelity WAV format and writes structured Markdown transcripts to your Inbox. Start it with Cmd+Shift+G.",
                    icon: "building.columns.fill"
                )
                
 //Card 3: Video & Media Translator
                profileCard(
                    profile: .videoTranslator,
                    title: "Video & Media Translator",
                    badge: "Bilingual",
                    headline: "Live foreign-to-English translation from Mac audio",
                    details: "Captures system audio from videos and remote calls without third-party drivers. Displays original foreign speech and live English subtitles side-by-side. Start it with Cmd+Shift+G.",
                    icon: "globe"
                )
            }
            
 //Escape Hatch
            Button(action: {
                finishOnboarding(with: nil, openPreferences: true)
            }) {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                    
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Let me choose myself")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(EchoTheme.onSlate)
                        Text("Skip profile presets and open full Preferences window.")
                            .font(.system(size: 10))
                            .foregroundColor(EchoTheme.onSlateTertiary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(EchoTheme.onSlateTertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.white.opacity(0.04))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            
            readinessChecklistCard
                .padding(.top, 2)
            
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }
    
    private var readinessChecklistCard: some View {
        let r = currentReadiness
        return VStack(alignment: .leading, spacing: 5) {
            Text("Setup Prerequisites Checklist:")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(EchoTheme.onSlateSecondary)

            HStack(spacing: 12) {
                readinessItem(
                    label: "Whisper Model",
                    isReady: r.isWhisperModelValid && r.isEngineLoaded,
                    fixAction: { currentStep = 2 }
                )
                readinessItem(
                    label: "Microphone",
                    isReady: r.isMicrophoneGranted,
                    fixAction: { currentStep = 1 }
                )
                readinessItem(
                    label: "Nemotron Diarizer",
                    isReady: r.isNemotronBundledValid,
                    isLoading: isDownloadingNemotron,
                    fixAction: nemotronDownloadFailed ? { downloadNemotronIfNeeded() } : nil,
                    fixLabel: "Retry"
                )
                readinessItem(
                    label: "Accessibility",
                    isReady: r.isAccessibilityGranted,
                    fixAction: { currentStep = 1 }
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private func readinessItem(
        label: String,
        isReady: Bool,
        isLoading: Bool = false,
        fixAction: (() -> Void)?,
        fixLabel: String = "Fix"
    ) -> some View {
        HStack(spacing: 4) {
            if isLoading && !isReady {
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 10, height: 10)
            } else {
                Image(systemName: isReady ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(isReady ? EchoTheme.green : EchoTheme.errorRed)
                    .font(.system(size: 10))
            }
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(isReady ? EchoTheme.onSlate : EchoTheme.onSlateSecondary)
            if !isReady && !isLoading, let fix = fixAction {
                Button(fixLabel) {
                    fix()
                }
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(EchoTheme.green)
                .buttonStyle(.plain)
            }
        }
    }

    private func downloadNemotronIfNeeded() {
        guard !isDownloadingNemotron else { return }
        if (try? Nemotron3ModelSeeder.prepareModelsDirectory()) != nil {
            nemotronDownloadFailed = false
            return
        }
        isDownloadingNemotron = true
        nemotronDownloadFailed = false
        Task {
            do {
                _ = try await Nemotron3ModelSeeder.downloadIfNeeded()
                await MainActor.run {
                    self.isDownloadingNemotron = false
                    self.nemotronDownloadFailed = false
                }
            } catch {
                await MainActor.run {
                    self.isDownloadingNemotron = false
                    self.nemotronDownloadFailed = true
                }
            }
        }
    }
    
    private func profileCard(
        profile: SetupProfile,
        title: String,
        badge: String?,
        headline: String,
        details: String,
        icon: String
    ) -> some View {
        let isSelected = selectedProfile == profile
        return Button(action: {
            selectedProfile = profile
        }) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13))
                    .foregroundColor(isSelected ? EchoTheme.green : EchoTheme.onSlateTertiary)
                    .padding(.top, 2)
                
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: icon)
                            .font(.system(size: 11))
                            .foregroundColor(isSelected ? EchoTheme.green : EchoTheme.onSlateSecondary)
                        
                        Text(title)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(EchoTheme.onSlate)
                        
                        if let badge = badge {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(isSelected ? EchoTheme.green : EchoTheme.onSlateSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(isSelected ? EchoTheme.green.opacity(0.2) : Color.white.opacity(0.08))
                                )
                        }
                        
                        Spacer()
                    }
                    
                    Text(headline)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(isSelected ? EchoTheme.onSlate : EchoTheme.onSlateSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    
                    Text(details)
                        .font(.system(size: 10))
                        .foregroundColor(EchoTheme.onSlateSecondary.opacity(0.85))
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)

                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? EchoTheme.greenSoft : EchoTheme.slate)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isSelected ? EchoTheme.green.opacity(0.6) : EchoTheme.slateLine, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
    
 //MARK: - Navigation Footer
    private var navigationFooter: some View {
        HStack {
            if currentStep > 0 {
                Button("Back") {
                    currentStep -= 1
                }
                .buttonStyle(EchoActionButtonStyle.slate(size: .regular))
            }
            
            Spacer()
            
            if currentStep < 3 {
                Button("Continue") {
                    currentStep += 1
                }
                .buttonStyle(EchoActionButtonStyle.green(size: .regular))
                .disabled(currentStep == 2 && (!isModelFileVerified(path: selectedModel.path) || modelDownloader.isDownloading))
            } else {
                Button("Complete Setup & Start Echo") {
                    finishOnboarding(with: selectedProfile)
                }
                .buttonStyle(EchoActionButtonStyle.green(size: .regular))
                .disabled(!currentReadiness.isReadyToComplete)
            }
        }
    }
    
 //MARK: - Actions & Helpers
    private var selectedModel: (name: String, path: String, lang: String, desc: String, size: String) {
        onboardingModels[selectedModelIndex]
    }

    private var currentReadiness: OnboardingReadiness {
        OnboardingReadiness.evaluate(
            modelPath: selectedModel.path,
            checkModelFile: { isModelFileVerified(path: $0) },
            checkMicrophone: { micGranted },
            checkAccessibility: { axGranted },
            checkNemotron: {
                if let bundle = Nemotron3ModelSeeder.bundledDirectory {
                    return Nemotron3ModelSeeder.isDirectoryValid(bundle)
                }
                return Nemotron3ModelSeeder.isDirectoryValid(Nemotron3ModelSeeder.fluidAudioCacheDirectory)
            },
            checkEngine: { appState.isEngineLoaded }
        )
    }

    private func ensureEngineLoadedIfModelPresent() {
        if isModelFileVerified(path: selectedModel.path) && !appState.isEngineLoaded {
            appState.updateConfig { cfg in
                cfg.modelPath = selectedModel.path
                cfg.language = selectedModel.lang
            }
        }
    }

    private func refreshPermissions() {
        micGranted = AudioCapture.checkMicrophonePermission()
        axGranted = TextInsertion.checkAccessibilityPermission(prompt: false)
    }
    
    private func startPermissionPolling() {
        permissionTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in
                refreshPermissions()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }
    
    private func stopPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }
    
    private func doesModelFileExist(path: String) -> Bool {
        let expanded = NSString(string: path).expandingTildeInPath
        return FileManager.default.fileExists(atPath: expanded)
    }

    private func isModelFileVerified(path: String) -> Bool {
        if modelVerificationStates[path] == .verified {
            return true
        }
        let expanded = NSString(string: path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        return ModelDownloader.isCachedAsVerified(at: url)
    }

    private func verifyModelFileAsync(path: String) {
        let expanded = NSString(string: path).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            if modelVerificationStates[path] != .unverified {
                modelVerificationStates[path] = .unverified
            }
            return
        }
        let url = URL(fileURLWithPath: expanded)
        if ModelDownloader.isCachedAsVerified(at: url) {
            modelVerificationStates[path] = .verified
            ensureEngineLoadedIfModelPresent()
            return
        }
        if modelVerificationStates[path] == .verifying {
            return
        }
        modelVerificationStates[path] = .verifying
        Task.detached(priority: .userInitiated) {
            do {
                let valid = try ModelDownloader.cachedVerifyLocalFile(at: url)
                await MainActor.run {
                    modelVerificationStates[path] = valid ? .verified : .failed("SHA-256 integrity mismatch")
                    if valid {
                        ensureEngineLoadedIfModelPresent()
                    }
                }
            } catch {
                await MainActor.run {
                    modelVerificationStates[path] = .failed(error.localizedDescription)
                }
            }
        }
    }
    
    private func startDownload(_ model: (name: String, path: String, lang: String, desc: String, size: String)) {
        let filename = URL(fileURLWithPath: (model.path as NSString).expandingTildeInPath).lastPathComponent
        modelVerificationStates[model.path] = .verifying
        modelDownloader.download(filename: filename, to: model.path, label: model.name) { success in
            appState.refreshModelAvailability()
            if success {
                modelVerificationStates[model.path] = .verified
                appState.updateConfig { cfg in
                    cfg.modelPath = model.path
                    cfg.language = model.lang
                }
            } else {
                modelVerificationStates[model.path] = .failed(modelDownloader.lastErrorMessage ?? "Download failed")
            }
        }
    }
    
    private func finishOnboarding(with profile: SetupProfile? = nil, openPreferences: Bool = false) {
        guard currentReadiness.isReadyToComplete || openPreferences else {
            AppLogger.shared.warn("Cannot complete onboarding: required prerequisites not satisfied", subsystem: "Onboarding")
            return
        }
        let selModel = selectedModel
        appState.updateConfig { cfg in
            cfg.hasCompletedOnboarding = true
            if isModelFileVerified(path: selModel.path) {
                cfg.modelPath = selModel.path
                cfg.language = selModel.lang
            }
            if let profile = profile {
                cfg.apply(profile: profile)
            }
        }
        let profileName = profile?.rawValue ?? (openPreferences ? "Custom (Preferences)" : "Default")
        AppLogger.shared.info("Completed first-run onboarding wizard. Configured model: \(selModel.name), Profile: \(profileName)", subsystem: "Onboarding")
        onComplete()
        if openPreferences {
            DispatchQueue.main.async {
                PreferencesWindowController.shared.showPreferences()
            }
        }
    }
}
