import SwiftUI
import AppKit

//MARK: - Voice & Audio Preferences Pane
public struct VoiceAudioPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var modelDownloader = ModelDownloader.shared
    @State private var isTelemetryExpanded: Bool = false
    @State private var showDeleteLiveSessionsConfirmation: Bool = false
    @State private var showAudioVaultDisclosure: Bool = false
    @State private var showFormatInfoPopover: Bool = false
    @State private var showModelTranslationInfoPopover: Bool = false
    
 //Model + Language choices
    private let modelOptions = [
 //--- Live Translation to English: Whisper Large-v3 (Higher accuracy, low-resource languages, ~3.1 GB) ---
        ("Whisper Large-v3 (Live Translation): Auto Detect", "~/.config/whisper-models/ggml-large-v3.bin", "auto"),
        ("Whisper Large-v3 (Live Translation): French", "~/.config/whisper-models/ggml-large-v3.bin", "fr"),
        ("Whisper Large-v3 (Live Translation): German", "~/.config/whisper-models/ggml-large-v3.bin", "de"),
        ("Whisper Large-v3 (Live Translation): Japanese", "~/.config/whisper-models/ggml-large-v3.bin", "ja"),
        ("Whisper Large-v3 (Live Translation): Korean", "~/.config/whisper-models/ggml-large-v3.bin", "ko"),
        ("Whisper Large-v3 (Live Translation): Mandarin", "~/.config/whisper-models/ggml-large-v3.bin", "zh"),
        ("Whisper Large-v3 (Live Translation): Spanish", "~/.config/whisper-models/ggml-large-v3.bin", "es"),
        ("Whisper Large-v3 (Live Translation): Vietnamese", "~/.config/whisper-models/ggml-large-v3.bin", "vi"),

 //--- Live Translation to English: Whisper Medium (Balanced speed & efficiency, ~1.5 GB) ---
        ("Whisper Medium (Live Translation): Auto Detect", "~/.config/whisper-models/ggml-medium.bin", "auto"),
        ("Whisper Medium (Live Translation): French", "~/.config/whisper-models/ggml-medium.bin", "fr"),
        ("Whisper Medium (Live Translation): German", "~/.config/whisper-models/ggml-medium.bin", "de"),
        ("Whisper Medium (Live Translation): Japanese", "~/.config/whisper-models/ggml-medium.bin", "ja"),
        ("Whisper Medium (Live Translation): Spanish", "~/.config/whisper-models/ggml-medium.bin", "es"),
        
 //--- Transcription Only (Non-Live Translation) ---
        ("Whisper Large Turbo: Auto Detect", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "auto"),
        ("Whisper Large Turbo: Cantonese", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "yue"),
        ("Whisper Large Turbo: English", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "en"),
        ("Whisper Large Turbo: French", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "fr"),
        ("Whisper Large Turbo: German", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "de"),
        ("Whisper Large Turbo: Japanese", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "ja"),
        ("Whisper Large Turbo: Korean", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "ko"),
        ("Whisper Large Turbo: Mandarin", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "zh"),
        ("Whisper Large Turbo: Spanish", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "es"),
        ("Whisper Large Turbo: Vietnamese", "~/.config/whisper-models/ggml-large-v3-turbo.bin", "vi"),
        ("Kotoba Whisper v2.0: Japanese", "~/.config/whisper-models/ggml-kotoba-whisper-v2.0.bin", "ja"),
        ("Whisper Base: English", "~/.config/whisper-models/ggml-base.en.bin", "en"),
        ("Whisper Medium: English", "~/.config/whisper-models/ggml-medium.en.bin", "en"),
        ("Whisper Small: Auto Detect", "~/.config/whisper-models/ggml-small.bin", "auto"),
        ("Whisper Small: English", "~/.config/whisper-models/ggml-small.en.bin", "en")
    ]
    
    private var modelDropdownItems: [EchoDropdownOption] {
        var items: [EchoDropdownOption] = []
        
        items.append(EchoDropdownOption.header("Live Translation to English"))
        for (idx, opt) in modelOptions.enumerated() where opt.0.contains("(Live Translation)") {
            items.append(EchoDropdownOption.item(
                title: opt.0,
                systemImageName: modelExists(opt) ? nil : "arrow.down.circle",
                isTrailingImage: true,
                index: idx
            ))
        }
        
        items.append(EchoDropdownOption.separator())
        items.append(EchoDropdownOption.header("Transcription Only"))
        for (idx, opt) in modelOptions.enumerated() where !opt.0.contains("(Live Translation)") {
            items.append(EchoDropdownOption.item(
                title: opt.0,
                systemImageName: modelExists(opt) ? nil : "arrow.down.circle",
                isTrailingImage: true,
                index: idx
            ))
        }
        
        return items
    }
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            preferenceSectionHeader("Model & Language")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRowCustom(
                        title: {
                            HStack(spacing: 4) {
                                Text("Selected Model")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(EchoTheme.onWhite)
                                
                                Button(action: { showModelTranslationInfoPopover.toggle() }) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 12))
                                        .foregroundColor(EchoTheme.onWhiteSecondary)
                                }
                                .buttonStyle(.plain)
                                .popover(isPresented: $showModelTranslationInfoPopover) {
                                    VStack(alignment: .leading, spacing: 7) {
                                        Text("Model & Language Guide")
                                            .font(.system(size: 12, weight: .bold))
                                        
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text("• **Live Translation:** Supported models (Whisper Medium or Whisper Large-v3) include translation weights. Echo offers to switch automatically when toggled.")
                                                .font(.system(size: 11))
                                            Text("• **Multiple Languages:** Use **Auto Detect** if the audio contains mixed or alternating spoken languages.")
                                                .font(.system(size: 11))
                                            Text("• **Language Selection:** Choosing the specific language provides the highest speed and accuracy for single-language audio.")
                                                .font(.system(size: 11))
                                        }
                                    }
                                    .padding(12)
                                    .frame(width: 290)
                                }
                                .help("Model compatibility for live translation")
                            }
                        },
                        subtitle: "Voice model and language"
                    ) {
                        VStack(alignment: .trailing, spacing: 4) {
                            EchoDropdownPicker(
                                items: modelDropdownItems,
                                selectedIndex: modelOptions.firstIndex(where: { $0.1 == appState.config.modelPath && $0.2 == appState.config.language })
                                    ?? modelOptions.firstIndex(where: { $0.1 == appState.config.modelPath })
                                    ?? 0,
                                onChange: { index in
                                    guard index >= 0 && index < modelOptions.count else { return }
                                    selectOrPromptDownload(modelOptions[index])
                                }
                            )
                            .frame(width: 240)

                            HStack(spacing: 4) {
                                Text(selectedModelInfo.source)
                                    .font(.system(size: 9.5))
                                    .foregroundColor(EchoTheme.onWhiteTertiary)
                                Text("•")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(EchoTheme.onWhiteTertiary)
                                Text(selectedModelInfo.license)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(EchoTheme.green)
                            }

                            HStack(spacing: 4) {
                                Image(systemName: "memorychip")
                                    .font(.system(size: 8.5))
                                    .foregroundColor(EchoTheme.onWhiteTertiary)
                                Text("\(HardwareGuidance.physicalMemoryGB) GB: \(HardwareGuidance.modelGuidanceNotice)")
                                    .font(.system(size: 8.5))
                                    .foregroundColor(EchoTheme.onWhiteTertiary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.trailing)
                            }
                            .frame(maxWidth: 240, alignment: .trailing)
                        }
                    }

                    preferenceRowDivider

                    preferenceSettingRow(
                        title: "Live Translation to English",
                        subtitle: appState.supportsTranslation
                            ? "Translates foreign speech to English in real time alongside transcription"
                            : "Requires Whisper Medium or Large-v3. Toggle to switch to a supported model"
                    ) {
                        EchoSwitch(
                            isOn: Binding(
                                get: { appState.config.translationEnabled },
                                set: { _ in appState.toggleLiveTranslation() }
                            ),
                            accessibilityLabel: "Live Translation to English"
                        )
                    }
                    
 //Shown only while an in-app model download is running (started
 //from the "Not Downloaded" alert below).
                    if modelDownloader.downloadingPath != nil,
                       let downloadingLabel = modelDownloader.downloadingLabel {
                        preferenceRowDivider
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(modelDownloader.isResumed
                                    ? "Resuming \(downloadingLabel)…"
                                    : "Downloading \(downloadingLabel)…")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(EchoTheme.onWhite)
                                Spacer()
                                Text("\(Int(modelDownloader.progress * 100))%")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(EchoTheme.onWhiteSecondary)
                                Button("Cancel") {
                                    modelDownloader.cancelDownload()
                                }
                                .buttonStyle(EchoActionButtonStyle.red(size: .mini))
                            }
                            ProgressView(value: modelDownloader.progress)
                                .tint(EchoTheme.green)
                        }
                        .padding(12)
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Whisper Models Folder",
                        subtitle: appState.config.modelPath
                    ) {
                        preferenceFolderButton(help: "Open ~/.config/whisper-models in Finder") {
                            appState.revealModelDirectory()
                        }
                    }
                }
            }
            
            preferenceSectionHeader("Audio Input Source")
            preferenceCard {
                preferenceSettingRow(
                    title: "Audio Capture Mode",
                    subtitle: "Choose between microphone voice input or internal system audio loopback"
                ) {
                    let modes = AudioInputMode.allCases
                    let currentIdx = modes.firstIndex(of: appState.config.audioInputMode) ?? 0
                    EchoDropdownPicker(
                        items: modes.map { EchoDropdownOption(title: $0.label, systemImageName: $0.iconName) },
                        selectedIndex: currentIdx,
                        onChange: { idx in
                            guard idx >= 0 && idx < modes.count else { return }
                            appState.setAudioInputMode(modes[idx])
                        }
                    )
                    .frame(width: 180)
                }
                
                if appState.config.audioInputMode == .systemAudio {
                    preferenceRowDivider
                    preferenceSettingRow(
                        title: "System Audio Capture",
                        subtitle: "Driverless Core Audio process tap is enabled for system audio loopback capture."
                    ) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(EchoTheme.green)
                            Text("Active (Core Audio)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(EchoTheme.green)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(EchoTheme.green.opacity(0.12))
                        .cornerRadius(6)
                    }

                    preferenceRowDivider
                    preferenceSettingRow(
                        title: "Include Microphone",
                        subtitle: "Also record your selected microphone as 'You' in Meeting Mode (takes effect on next session). Use headphones so speaker audio does not bleed into your mic; nearby room voices on the mic will also appear as 'You'."
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.includeMicrophoneInSystemAudio },
                            set: { appState.setIncludeMicrophoneInSystemAudio($0) }
                        ), accessibilityLabel: "Include Microphone")
                    }
                }

                if appState.config.audioInputMode == .microphone || appState.config.includeMicrophoneInSystemAudio {
                    preferenceRowDivider
                    VStack(alignment: .leading, spacing: 6) {
                        preferenceSettingRow(
                            title: "Active Input Device",
                            subtitle: "Select the audio hardware device for recording"
                        ) {
                            EchoDropdownPicker(
                                options: appState.availableDevices.isEmpty ? ["Default Microphone"] : appState.availableDevices.map { dev in
                                    dev.isDefault ? "\(dev.name) (Default)" : dev.name
                                },
                                selectedIndex: appState.availableDevices.firstIndex(where: { $0.id == appState.selectedDeviceID }) ?? 0,
                                onChange: { index in
                                    guard index >= 0 && index < appState.availableDevices.count else { return }
                                    let dev = appState.availableDevices[index]
                                    appState.selectMicrophone(id: dev.id)
                                }
                            )
                            .frame(width: 220)
                        }

                        if appState.isLiveStreaming || appState.isStartingLive || appState.isFinalizingLive {
                            Text("Device and Include Microphone changes apply on next session")
                                .font(.system(size: 10.5))
                                .foregroundColor(EchoTheme.onWhiteSecondary)
                                .padding(.horizontal, 14)
                                .padding(.bottom, 6)
                        }

                        if appState.config.audioInputMode == .systemAudio
                            && appState.config.includeMicrophoneInSystemAudio
                            && AudioCapture.isBluetoothInputDevice(uid: appState.config.selectedMicDeviceID) {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "info.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(EchoTheme.blue)
                                    .padding(.top, 1)
                                Text("Tip: Using an AirPods/Bluetooth mic switches macOS output to call-quality audio (HFP), which can lower remote transcription accuracy. Selecting MacBook Microphone while wearing AirPods for listening keeps full-quality stereo output.")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(EchoTheme.onWhiteSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                        }
                    }
                }
            }
            
            preferenceSectionHeader("Speaker Diarization")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Diarize by default",
                        subtitle: "Distinguish between multiple speakers (Speaker A, Speaker B). Keeps NVIDIA Nemotron 3 CoreML models resident on Apple Silicon. Automatically evicts after 10m idle to conserve unified RAM."
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.speakerDiarizationDefault },
                            set: { appState.setSpeakerDiarizationDefault($0) }
                        ), accessibilityLabel: "Diarize by default")
                    }
                }
            }
            
            preferenceSectionHeader("Audio Vault & Storage")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Save all Audio Recordings",
                        subtitle: appState.config.archiveAudioRecordings
                            ? "Keeps sound recordings in daily folders on your Mac"
                            : "Off (default): Meeting Mode still writes a temporary audio file while it runs, then permanently deletes it once the final transcript is done. Nothing is kept."
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.archiveAudioRecordings },
                            set: { newVal in
                                if newVal {
                                    showAudioVaultDisclosure = true
                                } else {
                                    appState.updateConfig { $0.archiveAudioRecordings = false }
                                }
                            }
                        ), accessibilityLabel: "Save all Audio Recordings")
                    }
                    
                    if appState.config.archiveAudioRecordings {
                        preferenceRowDivider
                        
                        preferenceSettingRowCustom(
                            title: {
                                HStack(spacing: 4) {
                                    Text("Audio Archive Format")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundColor(EchoTheme.onWhite)

                                    Button(action: { showFormatInfoPopover.toggle() }) {
                                        Image(systemName: "info.circle")
                                            .font(.system(size: 12))
                                            .foregroundColor(EchoTheme.onWhiteSecondary)
                                    }
                                    .buttonStyle(.plain)
                                    .popover(isPresented: $showFormatInfoPopover) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text("Which Format Should I Use?")
                                                .font(.system(size: 12, weight: .bold))
                                            Text("• **WAV (Recommended):** Bulletproof crash resilience. Audio plays normally even if your Mac abruptly restarts or loses power.")
                                                .font(.system(size: 11))
                                            Text("• **M4A (Space Saver):** Uses ~25% of the disk space, but in-flight recordings cannot be recovered if an abrupt system crash occurs.")
                                                .font(.system(size: 11))
                                        }
                                        .padding(10)
                                        .frame(width: 270)
                                    }
                                    .help("Which format should I use?")
                                }
                            },
                            subtitle: "Saves recording to your computer as a file."
                        ) {
                            HStack(spacing: 6) {
                                Button("AAC (.m4a)") {
                                    appState.updateConfig { $0.audioArchiveFormat = "m4a" }
                                }
                                .buttonStyle(appState.config.audioArchiveFormat == "m4a" ? EchoActionButtonStyle.green(size: .small) : EchoActionButtonStyle.grey(size: .small))

                                Button("WAV (.wav)") {
                                    appState.updateConfig { $0.audioArchiveFormat = "wav" }
                                }
                                .buttonStyle(appState.config.audioArchiveFormat == "wav" ? EchoActionButtonStyle.green(size: .small) : EchoActionButtonStyle.grey(size: .small))
                            }
                        }
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Live Session Files",
                        subtitle: "Transcripts and recordings in \(appState.config.resolvedInboxDumpPath)"
                    ) {
                        HStack(spacing: 6) {
                            preferenceFolderButton(help: "Open live sessions folder in Finder") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: appState.config.resolvedInboxDumpPath)
                            }
                            
                            preferenceTrashButton(help: "Permanently delete all Live-Session-*.md files and Recordings/ folder") {
                                showDeleteLiveSessionsConfirmation = true
                            }
                        }
                    }
                }
            }
            
 //Progressive Disclosure ("Setup Details") per Apple HIG & author spec
            preferenceSectionHeader("Hardware Telemetry")
            preferenceCard {
                VStack(spacing: 0) {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isTelemetryExpanded.toggle()
                        }
                    }) {
                        HStack {
                            Image(systemName: "waveform")
                                .font(.system(size: 12))
                                .foregroundColor(EchoTheme.green)
                            Text("Setup Details & Audio Metrics")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(EchoTheme.onWhite)
                            Spacer()
                            Image(systemName: isTelemetryExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(EchoTheme.onWhiteSecondary)
                        }
                        .padding(12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    
                    if isTelemetryExpanded {
                        Divider().background(EchoTheme.lineOnWhite).padding(.horizontal, 12)
                        
                        VStack(spacing: 10) {
                            HStack {
                                Text("Hardware Sample Rate")
                                    .font(.system(size: 12))
                                    .foregroundColor(EchoTheme.onWhite)
                                Spacer()
                                Text("\(Int(appState.hardwareSampleRate)) Hz → 16,000 Hz Resampled")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(EchoTheme.onWhiteSecondary)
                            }
                            
                            HStack {
                                Text("Channel Configuration")
                                    .font(.system(size: 12))
                                    .foregroundColor(EchoTheme.onWhite)
                                Spacer()
                                Text(appState.hardwareChannels == 1 ? "1 Channel (Mono)" : "\(appState.hardwareChannels) Channels (Downmixed)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(EchoTheme.onWhiteSecondary)
                            }
                            
                            HStack {
                                Text("In-Memory Buffer")
                                    .font(.system(size: 12))
                                    .foregroundColor(EchoTheme.onWhite)
                                Spacer()
                                Text("2048 frames (~42.6ms buffer latency)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(EchoTheme.onWhiteSecondary)
                            }
                            
 //Live Audio Meter
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Live Audio Input VU")
                                        .font(.system(size: 12))
                                        .foregroundColor(EchoTheme.onWhite)
                                    Spacer()
                                    Text(String(format: "RMS: %.3f", appState.audioLevelRMS))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(EchoTheme.onWhiteSecondary)
                                }
                                
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(Color.black.opacity(0.08))
                                            .frame(height: 6)
                                        
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(
                                                LinearGradient(
                                                    colors: [EchoTheme.green, EchoTheme.yellow, EchoTheme.errorRed],
                                                    startPoint: .leading,
                                                    endPoint: .trailing
                                                )
                                            )
                                            .frame(width: max(4, geo.size.width * CGFloat(appState.audioLevelPeak)), height: 6)
                                    }
                                }
                                .frame(height: 6)
                            }
                            .padding(.top, 4)
                        }
                        .padding(12)
                    }
                }
            }
            

        }
        .alert("Save all Audio Recordings?", isPresented: $showAudioVaultDisclosure) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On", role: .none) {
                appState.updateConfig { $0.archiveAudioRecordings = true }
            }
        } message: {
            Text("This keeps the sound recordings in your chosen folder. Everything remains 100% private and on your Mac only, never sent to any server or cloud.")
        }
        .alert("Delete All Live Session Files?", isPresented: $showDeleteLiveSessionsConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete All", role: .destructive) {
                let url = URL(fileURLWithPath: appState.config.resolvedInboxDumpPath)
                _ = LiveSessionWriter.deleteAllLiveSessionFiles(in: url)
            }
        } message: {
            Text("This will permanently delete all Live-Session-*.md files and the entire Recordings/ folder in \(appState.config.resolvedInboxDumpPath). This action cannot be undone.")
        }
    }
    
    private var selectedModelInfo: (source: String, license: String) {
        let path = appState.config.modelPath.lowercased()
        if path.contains("kotoba") {
            return ("Kotoba Technologies", "Apache 2.0")
        } else {
            return ("OpenAI Whisper (via ggml)", "MIT")
        }
    }

    private func modelExists(_ opt: (String, String, String)) -> Bool {
        FileManager.default.fileExists(atTildePath: opt.1)
    }

    private func selectOrPromptDownload(_ opt: (String, String, String)) {
        let isLiveTranslation = opt.0.contains("(Live Translation)")
        guard !modelExists(opt) else {
            appState.updateConfig { cfg in
                cfg.modelPath = opt.1
                cfg.language = opt.2
                if isLiveTranslation {
                    cfg.translationEnabled = true
                }
            }
            AppLogger.shared.info("Switched model to '\(opt.0)' (\(opt.1)) [Language: \(opt.2)]", subsystem: "Preferences")
            return
        }
        
        let resolved = NSString(string: opt.1).expandingTildeInPath
        let filename = URL(fileURLWithPath: resolved).lastPathComponent
        let hasResume = ModelDownloader.hasResumeData(for: filename)
        AppLogger.shared.warn("Selected model '\(opt.0)' file is missing at \(resolved)", subsystem: "Preferences")
        
        let alert = NSAlert()
        alert.messageText = hasResume ? "Resume Model Download" : "Model File Not Downloaded"
        alert.informativeText = hasResume
            ? "A previous download of '\(opt.0)' (\(filename)) was interrupted. You can resume from saved progress now."
            : "The weights for '\(opt.0)' (\(filename)) are not installed.\n\nEcho can download them now (~several hundred MB, from huggingface.co), or you can download the file yourself and place it in your whisper-models folder."
        alert.addButton(withTitle: hasResume ? "Resume Download" : "Download Now")
        alert.addButton(withTitle: "Reveal Model Folder")
        alert.addButton(withTitle: "Cancel")
        
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            startModelDownload(opt)
        case .alertSecondButtonReturn:
            appState.revealModelDirectory()
        default:
            break
        }
    }

    private func startModelDownload(_ opt: (String, String, String)) {
        let filename = URL(fileURLWithPath: opt.1).lastPathComponent
        let isLiveTranslation = opt.0.contains("(Live Translation)")
        modelDownloader.download(filename: filename, to: opt.1, label: opt.0) { success in
            appState.refreshModelAvailability()
            if success {
                appState.updateConfig { cfg in
                    cfg.modelPath = opt.1
                    cfg.language = opt.2
                    if isLiveTranslation {
                        cfg.translationEnabled = true
                    }
                }
                AppLogger.shared.info("Downloaded and switched to model '\(opt.0)' (\(opt.1))", subsystem: "Preferences")
            } else {
                let failureAlert = NSAlert()
                failureAlert.messageText = "Download Failed"
                failureAlert.informativeText = "Couldn't download '\(filename)' in-app: \(modelDownloader.lastErrorMessage ?? "unknown error").\n\nYou can download it manually instead and place it in your whisper-models folder."
                failureAlert.addButton(withTitle: "Open Download Page")
                failureAlert.addButton(withTitle: "Reveal Model Folder")
                failureAlert.addButton(withTitle: "Cancel")
                switch failureAlert.runModal() {
                case .alertFirstButtonReturn:
                    NSWorkspace.shared.open(ModelDownloader.manualDownloadURL(filename: filename))
                case .alertSecondButtonReturn:
                    appState.revealModelDirectory()
                default:
                    break
                }
            }
        }
    }
}
