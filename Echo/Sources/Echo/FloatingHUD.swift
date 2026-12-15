import SwiftUI
import AppKit
import Combine

//MARK: - Floating HUD View (Matching HUD.dc.html & Live Teleprompter)
public struct FloatingHUDView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var liveCoordinator: LiveStreamingCoordinator
    @State private var hasCopiedAll: Bool = false
    @State private var hasCopiedTranslation: Bool = false
    @AppStorage("meetingFontSize") private var meetingFontSize: Double = 12.0
    
    public init(appState: AppState) {
        self.appState = appState
        self.liveCoordinator = appState.stateMachine.liveCoordinator
    }
    
    private var isLiveStreaming: Bool {
        switch appState.currentState {
        case .starting, .streaming, .finalizing:
            return true
        default:
            return false
        }
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            dragHandlePill
            if isLiveStreaming {
                liveStreamingHeader
                if let warning = appState.liveAudioCapWarning {
                    liveAudioWarningBanner(warning)
                }
                if let micStatus = appState.secondaryMicStatus {
                    secondaryMicStatusBanner(micStatus)
                }
                Spacer(minLength: 4)
                liveStreamingBody
                Spacer(minLength: 4)
                streamingWaveformBody
                Spacer(minLength: 4)
                liveStreamingFooter
                if liveCoordinator.isTranslationEnabled {
                    translationDrawer
                }
            } else {
                normalRecordingHeader
                Spacer()
                normalWaveformBody
                Spacer()
                normalRecordingFooter
            }
        }
        .frame(
            minWidth: isLiveStreaming ? FloatingHUDController.minStreamingSize.width : FloatingHUDController.minNormalSize.width,
            maxWidth: isLiveStreaming ? .infinity : FloatingHUDController.minNormalSize.width,
            minHeight: isLiveStreaming ? (liveCoordinator.isTranslationEnabled ? FloatingHUDController.minStreamingTranslationSize.height : FloatingHUDController.minStreamingSize.height) : FloatingHUDController.minNormalSize.height,
            maxHeight: isLiveStreaming ? .infinity : FloatingHUDController.minNormalSize.height
        )
        .background(
            ZStack {
                WindowDragHandleRepresentable()
                RoundedRectangle(cornerRadius: 16)
                    .fill(EchoTheme.slate.opacity(0.92))
                    .allowsHitTesting(false)
                VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .allowsHitTesting(false)
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .bottomTrailing) {
            if isLiveStreaming {
                ResizeHandleRepresentable(isTranslationEnabled: liveCoordinator.isTranslationEnabled)
                    .frame(width: 36, height: 36)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: Color.black.opacity(0.35), radius: 20, x: 0, y: 10)
    }

    private var dragHandlePill: some View {
        HStack {
            Spacer()
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.white.opacity(0.25))
                .frame(width: 32, height: 3)
                .allowsHitTesting(false)
            Spacer()
        }
        .frame(height: 8)
        .padding(.top, 4)
        .background(WindowDragHandleRepresentable())
    }
    
 //MARK: - Normal Mode Components
    private var normalRecordingHeader: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(EchoTheme.green)
                    .frame(width: 7, height: 7)
                
                Text(formatTime(appState.elapsedSeconds))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlate)

                if case .recording(let mode, _) = appState.currentState {
                    let action = HotkeyAction(outputMode: mode)
                    HStack(spacing: 3) {
                        Image(systemName: action.systemImageName)
                            .font(.system(size: 8.5))
                        Text(action.shortTitle)
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundColor(EchoTheme.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(EchoTheme.green.opacity(0.18))
                    )
                }
            }
            
            Spacer()
            
            let remaining = max(0.0, appState.safetyCutoffSeconds - appState.elapsedSeconds)
            Text("-\(formatTime(remaining))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(EchoTheme.onSlateSecondary)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .background(WindowDragHandleRepresentable())
    }
    
    private var normalWaveformBody: some View {
        HStack(spacing: 3) {
            ForEach(0..<appState.waveformBars.count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(
                        LinearGradient(
                            colors: [EchoTheme.yellow, EchoTheme.green],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 3, height: max(6, CGFloat(appState.waveformBars[i]) * 34))
            }
        }
        .frame(height: 38)
        .padding(.horizontal, 18)
    }
    
    private var normalRecordingFooter: some View {
        HStack(spacing: 8) {
            Button(action: {
                appState.stopRecording(mode: .clipboardCopy)
            }) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.white.opacity(0.12))
                        .frame(width: 24, height: 24)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(EchoTheme.onSlate)
                        .frame(width: 10, height: 10)
                }
            }
            .buttonStyle(.plain)
            .help("Stop & Copy to Clipboard")
            
            Button(action: {
                appState.cancelRecording()
            }) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.white.opacity(0.12))
                        .frame(width: 24, height: 24)
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.onSlate)
                }
            }
            .buttonStyle(.plain)
            .help("Cancel Recording")
        }
        .padding(.bottom, 12)
    }
    
 //MARK: - Live Teleprompter Streaming Components
    private var liveStreamingHeader: some View {
        HStack {
            HStack(spacing: 6) {
                if appState.isStartingLive {
                    Circle()
                        .fill(EchoTheme.yellow)
                        .frame(width: 8, height: 8)
                    Text("STARTING")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.yellow)
                        .lineLimit(1)
                } else if appState.isFinalizingLive {
                    Circle()
                        .fill(EchoTheme.yellow)
                        .frame(width: 8, height: 8)
                    Text(appState.isDiarizationActive ? "FINALIZING" : "SAVING")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.yellow)
                        .lineLimit(1)
                } else {
                    Circle()
                        .fill(EchoTheme.recordRedOnDark)
                        .frame(width: 8, height: 8)
                    Text("LIVE")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.recordRedOnDark)
                        .lineLimit(1)
                }
                
                Text(formatTime(appState.elapsedSeconds))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlate)
                    .lineLimit(1)
                
                audioInputModePill
                
                if appState.isDiarizationActive {
                    HStack(spacing: 3) {
                        Image(systemName: "person.3.fill")
                            .font(.system(size: 8.5))
                        Text("Diarize")
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundColor(EchoTheme.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(EchoTheme.green.opacity(0.18))
                    )

                    if !appState.isFinalizingLive && !appState.isStartingLive {
                        Text("Labels may refine")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(EchoTheme.onSlateSecondary)
                            .lineLimit(1)
                    }
                }
            }
            .layoutPriority(1)
            
            Spacer(minLength: 8)
            
            HStack(spacing: 6) {
                if appState.isStartingLive {
                    HStack(spacing: 4) {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 10, height: 10)
                        Text("Connecting…")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(EchoTheme.blue)
                    .fixedSize(horizontal: true, vertical: false)
                } else if appState.isWaitingForSystemAudio {
                    HStack(spacing: 4) {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 10, height: 10)
                        Text("Waiting for audio…")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(EchoTheme.blue)
                    .fixedSize(horizontal: true, vertical: false)
                } else if appState.isFinalizingLive {
                    HStack(spacing: 4) {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 10, height: 10)
                        Text(appState.isDiarizationActive ? "Finalizing speakers…" : "Finalizing…")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(EchoTheme.yellow)
                    .fixedSize(horizontal: true, vertical: false)
                } else if liveCoordinator.chunkState == .transcribing {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9))
                        Text("Transcribing")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(EchoTheme.yellow)
                    .fixedSize(horizontal: true, vertical: false)
                }
                
                let wordCount = liveCoordinator.fullLiveTranscript.split { $0.isWhitespace }.count
                Text("\(wordCount) words")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .background(WindowDragHandleRepresentable())
    }

    private func liveAudioWarningBanner(_ warning: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundColor(EchoTheme.yellow)
            Text(warning)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(EchoTheme.onSlate)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: {
                appState.liveAudioCapWarning = nil
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .help("Dismiss warning")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(EchoTheme.yellow.opacity(0.15))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(EchoTheme.yellow.opacity(0.3), lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private func secondaryMicStatusBanner(_ status: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 9))
                .foregroundColor(EchoTheme.yellow)
            Text(status)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(EchoTheme.onSlate)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(EchoTheme.yellow.opacity(0.15))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(EchoTheme.yellow.opacity(0.3), lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    internal static func audioInputPillPresentation(
        mode: AudioInputMode,
        includeMic: Bool
    ) -> (label: String, icon: String) {
        switch mode {
        case .microphone:
            return (mode.shortLabel, mode.iconName)
        case .systemAudio:
            if includeMic {
                return ("Sys + Mic", "headphones")
            }
            return (mode.shortLabel, mode.iconName)
        }
    }

    private var audioInputModePill: some View {
        let showDualMic: Bool = {
            switch appState.currentState {
            case .streaming, .finalizing:
                return appState.isSecondaryMicActive
            default:
                return appState.config.includeMicrophoneInSystemAudio
            }
        }()
        let pill = Self.audioInputPillPresentation(mode: appState.activeAudioInputMode, includeMic: showDualMic)

        let helpName = (appState.activeAudioInputMode == .systemAudio && showDualMic)
            ? "System Audio + Microphone"
            : appState.activeAudioInputMode.displayName
        return Button(action: {
            appState.toggleAudioInputMode()
        }) {
            HStack(spacing: 3) {
                Image(systemName: pill.icon)
                    .font(.system(size: 8.5))
                Text(pill.label)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(appState.activeAudioInputMode == .systemAudio ? EchoTheme.blue : EchoTheme.onSlateSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(appState.activeAudioInputMode == .systemAudio ? EchoTheme.blue.opacity(0.18) : Color.white.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
 //the 6a4c66b disable-during-.starting patch is reverted.
 //DictationStateMachine.switchAudioInputSource now properly cancels-and-restarts a
 //pending start when the mode is switched mid-.starting (see its doc comment), so a tap
 //here during.starting does something again instead of being blocked - fast repeated
 //taps just fast-forward to whichever mode was tapped last.
        .help("Audio Input Source: \(helpName) (Click to switch)")
    }
    
    private var liveStreamingBody: some View {
        VStack(alignment: .leading, spacing: 3) {
 //Committed scrollback (main body) - dynamically expands to show at least 4-5 lines
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 2) {
                        let placeholderText = appState.isWaitingForSystemAudio ? "Waiting for system audio..." : "Listening..."
                        Text(liveCoordinator.currentTranscript.isEmpty ? placeholderText : liveCoordinator.currentTranscript)
                            .font(.system(size: CGFloat(meetingFontSize), weight: .regular))
                            .foregroundColor(liveCoordinator.currentTranscript.isEmpty ? EchoTheme.onSlateSecondary : EchoTheme.onSlate)
                            .lineSpacing(max(2, CGFloat(meetingFontSize) * 0.18))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        
 //Spare line / padding below the last transcription line so it never gets clipped or crowded
                        Color.clear
                            .frame(height: max(20, CGFloat(meetingFontSize) * 1.3))
                            .id("bottomAnchor")
                    }
                    .padding(.horizontal, 16)
                }
                .frame(minHeight: 80, maxHeight: .infinity)
                .onChange(of: liveCoordinator.currentTranscript) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("bottomAnchor", anchor: .bottom)
                    }
                }
                .onChange(of: liveCoordinator.interimPhrase) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("bottomAnchor", anchor: .bottom)
                    }
                }
            }
            
 //Hairline divider separating committed history from live provisional buffer
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
                .padding(.horizontal, 16)
            
 //In-progress provisional buffer line
            HStack(spacing: 4) {
                if !liveCoordinator.interimPhrase.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(EchoTheme.yellow.opacity(0.8))
                    Text(liveCoordinator.interimPhrase)
                        .font(.system(size: max(9.5, CGFloat(meetingFontSize) - 1.0), weight: .regular))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                        .italic()
                        .lineLimit(1)
                        .truncationMode(.head)
                } else {
                    Text(" ")
                        .font(.system(size: CGFloat(meetingFontSize)))
                }
            }
            .frame(height: max(16, CGFloat(meetingFontSize) + 4))
            .padding(.horizontal, 16)
        }
        .frame(minHeight: 104, maxHeight: .infinity)
    }
    
    private var streamingWaveformBody: some View {
        HStack(spacing: 3) {
            ForEach(0..<appState.waveformBars.count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(
                        LinearGradient(
                            colors: [EchoTheme.yellow, EchoTheme.green],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 3, height: max(5, CGFloat(appState.waveformBars[i]) * 20))
            }
        }
        .frame(height: 22)
        .padding(.horizontal, 18)
    }
    
    private var liveStreamingFooter: some View {
        VStack(spacing: 4) {
            if let alert = appState.liveTransparencyAlert {
                let isSilenceAlert = alert.contains("Didn't catch any speech")
                let hasRecognizedSpeech = !liveCoordinator.currentTranscript.isEmpty || !liveCoordinator.interimPhrase.isEmpty
                if !isSilenceAlert || !hasRecognizedSpeech {
                    Text(alert)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(EchoTheme.yellow)
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                }
            }
            
            HStack(spacing: 8) {
                Button(action: {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(liveCoordinator.fullLiveTranscript, forType: .string)
                    hasCopiedAll = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        hasCopiedAll = false
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: hasCopiedAll ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9, weight: .bold))
                        Text(hasCopiedAll ? "Copied!" : "Copy All")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(hasCopiedAll ? EchoTheme.green : EchoTheme.onSlate)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.12))
                    )
                }
                .buttonStyle(.plain)
                .help("Copy current transcript to clipboard")
                
                Button(action: {
                    appState.stopLiveStreaming()
                }) {
                    HStack(spacing: 4) {
                        if appState.isFinalizingLive {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 8, height: 8)
                        } else {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(EchoTheme.recordRedOnDark)
                                .frame(width: 8, height: 8)
                        }
                        Text(appState.isFinalizingLive ? (appState.isDiarizationActive ? "Finalizing speakers…" : "Saving…") : "Stop & Save")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(EchoTheme.onSlate)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(appState.isFinalizingLive ? EchoTheme.yellow.opacity(0.85) : Color.white.opacity(0.12))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(appState.isFinalizingLive ? Color.clear : EchoTheme.recordRedOnDark, lineWidth: 1.5)
                    )
                }
                .buttonStyle(FlatPressButtonStyle())
                .disabled(appState.isFinalizingLive)
                .help("Stop Live Session and Save to Disk")
                
                Button(action: {
                    appState.cancelRecording()
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                        .padding(5)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .help("Discard Live Session")
                
                Spacer()
                
 //Font size controls (- and + in bottom right)
                HStack(spacing: 3) {
                    Button(action: {
                        if meetingFontSize > 9.0 {
                            meetingFontSize -= 1.0
                        }
                    }) {
                        Image(systemName: "minus")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(meetingFontSize > 9.0 ? EchoTheme.onSlate : EchoTheme.onSlateSecondary.opacity(0.3))
                            .frame(width: 18, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.white.opacity(0.10))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(meetingFontSize <= 9.0)
                    .help("Decrease font size")
                    
                    Text("\(Int(meetingFontSize))")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                        .frame(width: 14)
                    
                    Button(action: {
                        if meetingFontSize < 22.0 {
                            meetingFontSize += 1.0
                        }
                    }) {
                        Image(systemName: "plus")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(meetingFontSize < 22.0 ? EchoTheme.onSlate : EchoTheme.onSlateSecondary.opacity(0.3))
                            .frame(width: 18, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.white.opacity(0.10))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(meetingFontSize >= 22.0)
                    .help("Increase font size")
                }
                .padding(.trailing, 22)
            }
            .padding(.horizontal, 14)
        }
        .padding(.bottom, 8)
    }

 //MARK: - Option A Docked Slide-Out Translation Drawer
    private var translationDrawer: some View {
        VStack(spacing: 0) {
 //Divider separating primary teleprompter from translation drawer
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)
                .padding(.horizontal, 14)
                .padding(.vertical, 4)

 //Header: Blue TRANSLATION badge & language pill / model warning
            translationDrawerHeader

 //Body: High-contrast translated text scrollview
            translationDrawerBody

 //Footer: Copy Translation button & corner resize handle
            translationDrawerFooter
        }
    }

    private var translationDrawerHeader: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "globe")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(EchoTheme.blue)
                Text("TRANSLATION (EN)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(EchoTheme.blue)
            }

            Spacer()

            if !appState.supportsTranslation {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8))
                    Text(!appState.isMultilingualModel ? "English-only model" : "Model cannot translate")
                        .font(.system(size: 9.5, weight: .medium))
                }
                .foregroundColor(EchoTheme.yellow)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(EchoTheme.yellow.opacity(0.15))
                )
                .help(!appState.isMultilingualModel ? "Select a multilingual model in Preferences for foreign translation" : "Turbo and Kotoba models are transcription-only. Select Whisper Medium in Preferences for English translation.")
            } else {
                let detected = (liveCoordinator.detectedLanguage ?? "Auto").uppercased()
                Text("[\(detected) ➔ EN]")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.08))
                    )
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 2)
        .padding(.bottom, 2)
    }

    private var translationDrawerBody: some View {
        VStack(alignment: .leading, spacing: 3) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 2) {
                        let text: String = {
                            if !appState.supportsTranslation {
                                return !appState.isMultilingualModel
                                    ? "English-only model in use. Switch to a multilingual model in Preferences."
                                    : "Selected model does not support translation to English. Switch to Whisper Medium in Preferences."
                            }
                            return liveCoordinator.currentTranslatedTranscript.isEmpty ? "Waiting for speech..." : liveCoordinator.currentTranslatedTranscript
                        }()
                        Text(text)
                            .font(.system(size: CGFloat(meetingFontSize), weight: .regular))
                            .foregroundColor((!appState.supportsTranslation || liveCoordinator.currentTranslatedTranscript.isEmpty) ? EchoTheme.onSlateSecondary : EchoTheme.onSlate)
                            .lineSpacing(max(2, CGFloat(meetingFontSize) * 0.18))
                            .frame(maxWidth: .infinity, alignment: .leading)

 //Spare line / padding below the last translation line
                        Color.clear
                            .frame(height: max(20, CGFloat(meetingFontSize) * 1.3))
                            .id("translationBottomAnchor")
                    }
                    .padding(.horizontal, 16)
                }
                .frame(minHeight: 48, maxHeight: .infinity)
                .onChange(of: liveCoordinator.currentTranslatedTranscript) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("translationBottomAnchor", anchor: .bottom)
                    }
                }
                .onChange(of: liveCoordinator.translatedInterimPhrase) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("translationBottomAnchor", anchor: .bottom)
                    }
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
                .padding(.horizontal, 16)

            HStack(spacing: 4) {
                if !liveCoordinator.translatedInterimPhrase.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(EchoTheme.blue.opacity(0.8))
                    Text(liveCoordinator.translatedInterimPhrase)
                        .font(.system(size: max(9.5, CGFloat(meetingFontSize) - 1.0), weight: .regular))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                        .italic()
                        .lineLimit(1)
                        .truncationMode(.head)
                } else {
                    Text(" ")
                        .font(.system(size: CGFloat(meetingFontSize)))
                }
            }
            .frame(height: max(16, CGFloat(meetingFontSize) + 4))
            .padding(.horizontal, 16)
        }
        .frame(minHeight: 64, maxHeight: .infinity)
    }

    private var translationDrawerFooter: some View {
        HStack(spacing: 8) {
            Button(action: {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(liveCoordinator.fullLiveTranslatedTranscript, forType: .string)
                hasCopiedTranslation = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    hasCopiedTranslation = false
                }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: hasCopiedTranslation ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9, weight: .bold))
                    Text(hasCopiedTranslation ? "Copied!" : "Copy Translation")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundColor(hasCopiedTranslation ? EchoTheme.green : EchoTheme.blue)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.white.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .help("Copy English translation to clipboard")

            Spacer()
        }
        .padding(.leading, 14)
        .padding(.trailing, 24)
        .padding(.bottom, 8)
    }
    
    private func formatTime(_ time: TimeInterval) -> String {
        let hours = Int(time) / 3600
        let minutes = (Int(time) % 3600) / 60
        let seconds = Int(time) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

//MARK: - Dynamic Corner Resize Handle (Native AppKit Drag & Cursor)
private struct ResizeHandleRepresentable: NSViewRepresentable {
    var isTranslationEnabled: Bool

    func makeNSView(context: Context) -> CornerResizeNSView {
        let view = CornerResizeNSView()
        view.isTranslationEnabled = isTranslationEnabled
        return view
    }

    func updateNSView(_ nsView: CornerResizeNSView, context: Context) {
        nsView.isTranslationEnabled = isTranslationEnabled
    }
}

private final class CornerResizeNSView: NSView {
    var isTranslationEnabled: Bool = false
    private var initialMouseLocation: NSPoint = .zero
    private var initialWindowFrame: NSRect = .zero
    private var isDragging = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.toolTip = "Drag corner to resize"
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.toolTip = "Drag corner to resize"
    }

    override var isFlipped: Bool { return true }

 //Critical: Prevents NSWindow.isMovableByWindowBackground from treating this view as a window drag
    override var mouseDownCanMoveWindow: Bool {
        return false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        setResizeCursor()
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: getResizeCursor())
    }

 ///this used to reach for the diagonal resize cursor
 ///via a private, undocumented AppKit selector (`_windowResizeNorthWestSouthEastCursor`,
 ///called through `NSCursor.perform(_:)`). AppKit has no *public* NW-SE resize cursor, so
 ///that selector is a well-known community workaround, but it's still private API: fragile
 ///across macOS versions (Apple can rename/remove it with no notice) and exactly the kind
 ///of `NSCursor.perform(Selector(("...")))` pattern App Store review's static analysis
 ///flags. Replaced with a small cursor reviewer draws once and caches - public APIs only
 ///(`NSImage`, `CGContext`, `NSCursor(image:hotSpot:)`), so this is safe for App Store
 ///distribution as well as direct/notarized.
    private func getResizeCursor() -> NSCursor {
        CornerResizeNSView.diagonalResizeCursor
    }

    private func setResizeCursor() {
        getResizeCursor().set()
    }

 ///Built once and reused for the lifetime of the process - a two-tone (black halo + white
 ///core) diagonal double-headed arrow along the NW-SE axis, echoing the look of AppKit's
 ///own cursors (which use the same halo trick so the cursor stays legible over any
 ///background color, including the HUD's own dark chrome or whatever the corner happens to
 ///be sitting over on screen).
    private static let diagonalResizeCursor: NSCursor = {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size)
        image.lockFocus()
        if let context = NSGraphicsContext.current?.cgContext {
            func drawArrow(lineWidth: CGFloat, color: NSColor) {
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(lineWidth)
                context.setLineCap(.round)
                context.setLineJoin(.round)

 //Main diagonal shaft (top-left to bottom-right)
                context.move(to: CGPoint(x: 4, y: 4))
                context.addLine(to: CGPoint(x: 16, y: 16))

 //Top-left arrowhead
                context.move(to: CGPoint(x: 4, y: 4))
                context.addLine(to: CGPoint(x: 4, y: 8))
                context.move(to: CGPoint(x: 4, y: 4))
                context.addLine(to: CGPoint(x: 8, y: 4))

 //Bottom-right arrowhead
                context.move(to: CGPoint(x: 16, y: 16))
                context.addLine(to: CGPoint(x: 16, y: 12))
                context.move(to: CGPoint(x: 16, y: 16))
                context.addLine(to: CGPoint(x: 12, y: 16))

                context.strokePath()
            }

 //Wider dark halo first, then a thinner light core on top - keeps the cursor
 //visible whether it's sitting over light or dark content.
            drawArrow(lineWidth: 3.5, color: NSColor.black.withAlphaComponent(0.65))
            drawArrow(lineWidth: 1.5, color: NSColor.white)
        }
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let window = self.window else { return }
        isDragging = true
        initialMouseLocation = NSEvent.mouseLocation
        initialWindowFrame = window.frame
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let window = self.window else { return }
        let currentMouse = NSEvent.mouseLocation
        let deltaX = currentMouse.x - initialMouseLocation.x
        let deltaY = currentMouse.y - initialMouseLocation.y

        let minW = FloatingHUDController.minStreamingSize.width
        let minH = isTranslationEnabled
            ? FloatingHUDController.minStreamingTranslationSize.height
            : FloatingHUDController.minStreamingSize.height

        let newWidth = max(minW, initialWindowFrame.width + deltaX)
        let newHeight = max(minH, initialWindowFrame.height - deltaY)
        let newY = initialWindowFrame.origin.y + (initialWindowFrame.height - newHeight)

        let newFrame = NSRect(
            x: initialWindowFrame.origin.x,
            y: newY,
            width: newWidth,
            height: newHeight
        )
        window.setFrame(newFrame, display: true)

        UserDefaults.standard.set(newWidth, forKey: "meetingHUDWidth")
        UserDefaults.standard.set(newHeight, forKey: "meetingHUDHeight")
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let alpha: CGFloat = isDragging ? 0.85 : (isHovered ? 0.65 : 0.30)
        context.setStrokeColor(NSColor.white.withAlphaComponent(alpha).cgColor)
        context.setLineWidth(1.5)
        context.setLineCap(.round)

        let w = bounds.width
        let h = bounds.height
        let inset: CGFloat = 8.0

 //Long diagonal line
        context.move(to: CGPoint(x: w - inset, y: h - inset - 10))
        context.addLine(to: CGPoint(x: w - inset - 10, y: h - inset))

 //Middle diagonal line
        context.move(to: CGPoint(x: w - inset, y: h - inset - 6))
        context.addLine(to: CGPoint(x: w - inset - 6, y: h - inset))

 //Short diagonal line
        context.move(to: CGPoint(x: w - inset, y: h - inset - 2))
        context.addLine(to: CGPoint(x: w - inset - 2, y: h - inset))

        context.strokePath()
    }
}

//MARK: - Explicit Window Drag Handle (B2 Fix for macOS 27.2)
public final class WindowDragHandleNSView: NSView {
    public override var mouseDownCanMoveWindow: Bool {
        return true
    }

    public override func mouseDown(with event: NSEvent) {
        guard let window = self.window else {
            super.mouseDown(with: event)
            return
        }
        window.performDrag(with: event)
    }
}

public struct WindowDragHandleRepresentable: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> WindowDragHandleNSView {
        let view = WindowDragHandleNSView()
        view.wantsLayer = true
        return view
    }

    public func updateNSView(_ nsView: WindowDragHandleNSView, context: Context) {}
}

//MARK: - Non-Activating Floating Panel (Zero-Focus Steal)
public final class HUDPanel: NSPanel {
    public override var canBecomeKey: Bool { return false }
    public override var canBecomeMain: Bool { return false }
    
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isMovableByWindowBackground = true
        self.minSize = FloatingHUDController.minStreamingSize
    }
}

//MARK: - Floating Toast Panel for Notices
public final class HUDToastPanel: NSPanel {
    public override var canBecomeKey: Bool { return false }
    public override var canBecomeMain: Bool { return false }
    
    public init(message: String) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 44),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.ignoresMouseEvents = true
        
        let view = HUDToastView(message: message)
        let hostingController = NSHostingController(rootView: view)
        hostingController.view.layer?.backgroundColor = .clear
        self.contentViewController = hostingController
    }
}

public struct HUDToastView: View {
    let message: String
    
    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(EchoTheme.yellow)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(EchoTheme.onSlate)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(EchoTheme.slateDeep.opacity(0.95))
                .background(
                    VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(EchoTheme.slateLine, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.3), radius: 10, x: 0, y: 5)
    }
}

//MARK: - Floating HUD Controller
@MainActor
public final class FloatingHUDController: NSObject {
    public static let minStreamingSize = NSSize(width: 380, height: 218)
    public static let minStreamingTranslationSize = NSSize(width: 380, height: 340)
    public static let minNormalSize = NSSize(width: 340, height: 108)
    
    private func streamingSize(translationEnabled: Bool) -> NSSize {
        let minH = translationEnabled ? Self.minStreamingTranslationSize.height : Self.minStreamingSize.height
        let w = UserDefaults.standard.double(forKey: "meetingHUDWidth")
        let h = UserDefaults.standard.double(forKey: "meetingHUDHeight")
        let width = w >= Self.minStreamingSize.width ? w : Self.minStreamingSize.width
        let height = h >= minH ? h : minH
        return NSSize(width: width, height: height)
    }

    private var hudWindow: HUDPanel?
    private var toastWindow: HUDToastPanel?
    private var toastDismissTask: Task<Void, Never>?
    private let appState: AppState
    private var cancellables = Set<AnyCancellable>()
    
 ///Reports whether the floating HUD window is currently visible on screen.
    public var isHUDVisible: Bool {
        return hudWindow?.isVisible ?? false
    }
    
    public convenience override init() {
        self.init(appState: .shared)
    }
    
    public init(appState: AppState) {
        self.appState = appState
        super.init()
        
        setupHUDWindow()
        observeRecordingState()
        appState.hudController = self
    }

 ///Displays a floating notice toast.
    public func showToastNotice(_ message: String, duration: TimeInterval = 3.0) {
        toastDismissTask?.cancel()
        toastWindow?.orderOut(nil)
        
        let panel = HUDToastPanel(message: message)
        let fittingSize = panel.contentViewController?.view.fittingSize ?? NSSize(width: 360, height: 44)
        let finalWidth = max(fittingSize.width + 20, 360)
        let size = NSSize(width: finalWidth, height: max(fittingSize.height, 44))
        panel.setContentSize(size)
        
        if let screen = NSScreen.main {
            let x = screen.visibleFrame.origin.x + (screen.visibleFrame.width - size.width) / 2
            let y = screen.visibleFrame.origin.y + 140
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1.0
        }
        self.toastWindow = panel
        
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            if !Task.isCancelled {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.3
                    panel.animator().alphaValue = 0.0
                }, completionHandler: {
                    panel.orderOut(nil)
                })
            }
        }
    }
    
    private func setupHUDWindow() {
        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: Self.minStreamingSize.width, height: Self.minStreamingSize.height))
        let hostingController = NSHostingController(rootView: FloatingHUDView(appState: appState))
        hostingController.view.layer?.backgroundColor = .clear
        panel.contentViewController = hostingController
        self.hudWindow = panel
    }
    
    private func observeRecordingState() {
        Publishers.CombineLatest3(appState.$currentState, appState.$config, appState.stateMachine.liveCoordinator.$isTranslationEnabled)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, config, isTranslation in
                guard let self = self else { return }
                let isActive: Bool
                switch state {
                case .recording, .streaming, .starting, .finalizing:
                    isActive = true
                default:
                    isActive = false
                }
                
                if isActive, config.hudEnabled {
                    let isStreaming: Bool
                    switch state {
                    case .streaming, .starting, .finalizing:
                        isStreaming = true
                    default:
                        isStreaming = false
                    }
                    let targetSize = isStreaming ? self.streamingSize(translationEnabled: isTranslation) : Self.minNormalSize
                    let minSize = isStreaming ? (isTranslation ? Self.minStreamingTranslationSize : Self.minStreamingSize) : Self.minNormalSize
                    
                    if let window = self.hudWindow {
                        window.minSize = minSize
                        if !window.isVisible {
                            window.setContentSize(targetSize)
                            if let screen = NSScreen.main {
                                let x = screen.visibleFrame.origin.x + (screen.visibleFrame.width - targetSize.width) / 2
                                let y = screen.visibleFrame.origin.y + 120
                                window.setFrameOrigin(NSPoint(x: x, y: y))
                            }
                        } else if isStreaming {
                            let currentFrame = window.frame
                            if isTranslation && currentFrame.height < Self.minStreamingTranslationSize.height {
                                let diff = Self.minStreamingTranslationSize.height - currentFrame.height
                                let newFrame = NSRect(
                                    x: currentFrame.origin.x,
                                    y: currentFrame.origin.y - diff,
                                    width: currentFrame.width,
                                    height: Self.minStreamingTranslationSize.height
                                )
                                window.setFrame(newFrame, display: true, animate: true)
                            } else if !isTranslation && currentFrame.height > targetSize.height {
 //, 2026-09-13: mirror the grow branch above - previously
 //turning translation off left the window oversized with an empty
 //drawer area, since nothing shrank it back down. targetSize here
 //is streamingSize(translationEnabled: false), which floors at
 //minStreamingSize but still respects a larger user-dragged custom
 //height saved before translation grew the window.
                                let diff = currentFrame.height - targetSize.height
                                let newFrame = NSRect(
                                    x: currentFrame.origin.x,
                                    y: currentFrame.origin.y + diff,
                                    width: currentFrame.width,
                                    height: targetSize.height
                                )
                                window.setFrame(newFrame, display: true, animate: true)
                            }
                        } else if !isStreaming && window.frame.size != targetSize {
                            window.setContentSize(targetSize)
                        }
                    }
                    self.showHUD()
                } else {
                    self.hideHUD()
                }
            }
            .store(in: &cancellables)
    }
    
    public func showHUD(animated: Bool = true) {
 //7e42782 widened observeRecordingState's trigger
 //from appState.$currentState alone to CombineLatest(state, config) so the HUD
 //reacts to hudEnabled toggling live mid-recording - correct for that goal, but
 //it means ANY config mutation during an active recording (adjusting the safety
 //cutoff slider, rebinding a hotkey, anything routed through
 //AppState.updateConfig) now re-fires this sink too. Without this guard,
 //showHUD re-ran unconditionally every time: re-centering the window and
 //resetting alphaValue to 0 before fading back in, i.e. the visible HUD would
 //jump back to its default position and flicker through a fade-in on every
 //unrelated config change, mid-recording. hideHUD already guards on
 //window.isVisible for exactly this reason; showHUD just didn't have the
 //matching guard.
        guard let window = hudWindow, !window.isVisible else { return }
        
        let isStreaming: Bool
        switch appState.currentState {
        case .streaming, .starting, .finalizing:
            isStreaming = true
        default:
            isStreaming = false
        }
        let isTranslation = isStreaming && (appState.stateMachine.liveCoordinator.isTranslationEnabled || appState.config.translationEnabled)
        let targetSize = isStreaming ? self.streamingSize(translationEnabled: isTranslation) : Self.minNormalSize
        let minSize = isStreaming ? (isTranslation ? Self.minStreamingTranslationSize : Self.minStreamingSize) : Self.minNormalSize
        window.minSize = minSize
        window.setContentSize(targetSize)
        
 //Position HUD centered horizontally in lower third of primary screen
        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            let x = screenFrame.origin.x + (screenFrame.width - targetSize.width) / 2
            let y = screenFrame.origin.y + 120
            window.setFrameOrigin(NSPoint(x: x, y: y))
        }
        
        if animated {
            window.alphaValue = 0.0
            window.orderFrontRegardless()
            
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                window.animator().alphaValue = 1.0
            }
        } else {
            window.alphaValue = 1.0
            window.orderFrontRegardless()
        }
    }
    
    public func hideHUD(animated: Bool = true) {
        guard let window = hudWindow, window.isVisible else { return }
        
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                window.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor in
                    window.orderOut(nil)
                }
            })
        } else {
            window.alphaValue = 0.0
            window.orderOut(nil)
        }
    }
}
