import SwiftUI
import AppKit

//MARK: - Design System Tokens
public enum EchoTheme {
    public static let slate = Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0)
    public static let slateDeep = Color(red: 0x2C/255.0, green: 0x2E/255.0, blue: 0x2D/255.0)
    public static let slateRaised = Color(red: 0x4D/255.0, green: 0x50/255.0, blue: 0x4E/255.0)
    public static let onSlate = Color(red: 0xF3/255.0, green: 0xF3/255.0, blue: 0xF2/255.0)
    public static let onSlateSecondary = Color(red: 0xAF/255.0, green: 0xB1/255.0, blue: 0xAD/255.0)
    public static let onSlateTertiary = Color(red: 0x7E/255.0, green: 0x80/255.0, blue: 0x7C/255.0)
    public static let slateLine = Color.white.opacity(0.10)
    
    public static let white = Color.white
    public static let onWhite = Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0)
    public static let onWhiteSecondary = Color(red: 0x71/255.0, green: 0x73/255.0, blue: 0x6E/255.0)
    public static let onWhiteTertiary = Color(red: 0xA3/255.0, green: 0xA5/255.0, blue: 0xA0/255.0)
    public static let lineOnWhite = Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0).opacity(0.12)
    
    public static let green = Color(red: 0x67/255.0, green: 0xB3/255.0, blue: 0x46/255.0)
    public static let greenSoft = Color(red: 0x67/255.0, green: 0xB3/255.0, blue: 0x46/255.0).opacity(0.20)
    public static let blue = Color(red: 0x55/255.0, green: 0x76/255.0, blue: 0xD1/255.0)
    public static let blueSoft = Color(red: 0x55/255.0, green: 0x76/255.0, blue: 0xD1/255.0).opacity(0.18)
    public static let yellow = Color(red: 0xFF/255.0, green: 0xCD/255.0, blue: 0x00/255.0)
    public static let errorRed = Color(red: 0xD6/255.0, green: 0x48/255.0, blue: 0x3F/255.0)
    public static let recordRedOnDark = Color(red: 0xF2/255.0, green: 0x76/255.0, blue: 0x6D/255.0)
}

public struct FlatPressButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

//MARK: - Menu Bar Popover View (300px Translucent Slate)
public struct MenuBarView: View {
    @ObservedObject var appState: AppState
    var onOpenPreferences: () -> Void
    var onQuit: () -> Void
    @State private var hasCopied: Bool = false
    
    public init(
        appState: AppState,
        onOpenPreferences: @escaping () -> Void = {},
        onQuit: @escaping () -> Void = {}
    ) {
        self.appState = appState
        self.onOpenPreferences = onOpenPreferences
        self.onQuit = onQuit
    }
    
    public var body: some View {
        VStack(spacing: 0) {
 //Header
            headerView
            
            Divider()
                .background(EchoTheme.slateLine)
            
 //Dynamic State Body
            ZStack {
                switch appState.currentState {
                case .idle:
                    idleBody
                case .starting(let mode, _):
                    startingBody(mode: mode)
                case .recording:
                    recordingBody
                case .streaming:
                    streamingBody
                case .finalizing:
                    finalizingBody
                case .transcribing:
                    transcribingBody
                case .error(let reason):
                    errorBody(reason: reason)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 195)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .frame(width: 300)
        .background(EchoTheme.slate.opacity(0.96))
    }
    
 //MARK: - Header
    private var headerView: some View {
        HStack {
            Image(systemName: "waveform.badge.mic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(EchoTheme.green)
            Text("Echo")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(EchoTheme.onSlate)
            
            Spacer()
            
            HStack(spacing: 10) {
                Button(action: {
                    appState.toggleKeepMenuOpen()
                }) {
                    ZStack {
                        Circle()
                            .fill(appState.config.keepMenuOpen ? EchoTheme.greenSoft : Color.white.opacity(0.06))
                            .frame(width: 24, height: 24)
                        Image(systemName: appState.config.keepMenuOpen ? "pin.fill" : "pin")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(appState.config.keepMenuOpen ? EchoTheme.green : EchoTheme.onSlateSecondary)
                    }
                }
                .buttonStyle(.plain)
                .help(appState.config.keepMenuOpen ? "Window pinned open (Click to enable auto-hide)" : "Auto-hide enabled (Click to pin open)")
                
                Button(action: {
                    appState.toggleDiarizationActive()
                }) {
                    ZStack {
                        Circle()
                            .fill(appState.isDiarizationActive ? EchoTheme.greenSoft : Color.white.opacity(0.06))
                            .frame(width: 24, height: 24)
                        Image(systemName: appState.isDiarizationActive ? "person.3.fill" : "person.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(appState.isDiarizationActive ? EchoTheme.green : EchoTheme.onSlateSecondary)
                    }
                }
                .buttonStyle(.plain)
                .help(appState.isDiarizationActive ? "Multi-Speaker Diarization: ON for next recording (Click to disable)" : "Single-Speaker (Diarization OFF) for next recording (Click to enable)")
                
                Button(action: onOpenPreferences) {
                    ZStack {
                        Circle()
                            .fill(EchoTheme.blueSoft)
                            .frame(width: 24, height: 24)
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(EchoTheme.blue)
                    }
                }
                .buttonStyle(.plain)
                .help("Preferences")
                
                Button(action: onQuit) {
                    ZStack {
                        Circle()
                            .fill(EchoTheme.errorRed.opacity(0.15))
                            .frame(width: 24, height: 24)
                        Image(systemName: "power")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(EchoTheme.errorRed)
                    }
                }
                .buttonStyle(.plain)
                .help("Quit Echo")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
    
 //MARK: - Idle State
    private var idleBody: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 48, height: 48)
                Image(systemName: "mic.fill")
                    .font(.system(size: 20))
                    .foregroundColor(EchoTheme.onSlateSecondary)
            }
            
            Text("Ready to listen")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(EchoTheme.onSlate)
            
            if appState.config.isPrimaryShortcutBound && appState.config.isSecondaryShortcutBound {
                Text("Press \(appState.config.primaryShortcut) or \(appState.config.secondaryShortcut) anywhere")
                    .font(.system(size: 11.5))
                    .foregroundColor(EchoTheme.onSlateSecondary)
            } else if appState.config.isPrimaryShortcutBound {
                Text("Press \(appState.config.primaryShortcut) anywhere")
                    .font(.system(size: 11.5))
                    .foregroundColor(EchoTheme.onSlateSecondary)
            } else if appState.config.isSecondaryShortcutBound {
                Text("Press \(appState.config.secondaryShortcut) anywhere")
                    .font(.system(size: 11.5))
                    .foregroundColor(EchoTheme.onSlateSecondary)
            } else {
                Text("Click below to start")
                    .font(.system(size: 11.5))
                    .foregroundColor(EchoTheme.onSlateSecondary)
            }
            
 //Last Transcript White Card
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center) {
                    Text("LAST TRANSCRIPT")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                    
                    Spacer()
                    
                    if appState.lastTimestamp != nil && !appState.lastTranscript.isEmpty {
                        Button(action: {
                            if appState.copyLastTranscriptToClipboard() {
                                hasCopied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    hasCopied = false
                                }
                            }
                        }) {
                            HStack(spacing: 3) {
                                Image(systemName: hasCopied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 8, weight: .bold))
                                Text(hasCopied ? "Copied!" : "Copy to Clipboard")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundColor(hasCopied ? EchoTheme.green : EchoTheme.blue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(hasCopied ? EchoTheme.greenSoft : EchoTheme.blueSoft)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                
                Text("\"\(appState.lastTranscript)\"")
                    .font(.system(size: 11))
                    .foregroundColor(EchoTheme.onWhite)
                    .lineLimit(2)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(EchoTheme.white)
            )
            .padding(.top, 4)
            
            HStack(spacing: 8) {
                menuBarActionButton(isPrimary: true)
                menuBarActionButton(isPrimary: false)
            }
            .padding(.top, 4)

 //Live Translation Quick Toggle
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 11))
                    .foregroundColor(appState.config.translationEnabled ? EchoTheme.blue : EchoTheme.onSlateSecondary)
                Text("Live Translation to English")
                    .font(.system(size: 11))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                if !appState.supportsTranslation {
                    Text("REQUIRES MEDIUM")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundColor(EchoTheme.blue)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(EchoTheme.blueSoft)
                        )
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { appState.config.translationEnabled },
                    set: { _ in appState.toggleLiveTranslation() }
                ))
                .toggleStyle(.switch)
                .tint(EchoTheme.green)
                .scaleEffect(0.7)
                .labelsHidden()
            }
            .padding(.horizontal, 2)
            .padding(.top, 2)
            .help(appState.supportsTranslation ? "Translate foreign speech to English in real time" : "Model cannot translate: toggle to switch to Whisper Medium or Large-v3")
        }
    }

    private func menuBarActionButton(isPrimary: Bool) -> some View {
        let action = isPrimary ? appState.config.primaryAction : appState.config.secondaryAction
        let isBound = isPrimary ? appState.config.isPrimaryShortcutBound : appState.config.isSecondaryShortcutBound
        let shortcut = isPrimary ? appState.config.primaryShortcut : appState.config.secondaryShortcut
        let isMeeting = action == .meetingMode

        return Button(action: {
            HotkeyRouter.handle(isPrimary: isPrimary)
        }) {
            HStack(spacing: 5) {
                Image(systemName: action.systemImageName)
                    .font(.system(size: 10, weight: .semibold))
                
                VStack(alignment: .leading, spacing: 1) {
                    Text(action.buttonTitle)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    
                    if isBound {
                        Text(shortcut)
                            .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isMeeting ? EchoTheme.blue : EchoTheme.green)
            )
        }
        .buttonStyle(.plain)
        .help("\(isPrimary ? "Primary" : "Secondary") action: \(action.title)\(isBound ? " (\(shortcut))" : "")")
    }
    
 //MARK: - Streaming State
    private var streamingBody: some View {
        let coordinator = appState.stateMachine.liveCoordinator
        return VStack(spacing: 10) {
 //Live status & timer row
            HStack(spacing: 6) {
                Circle()
                    .fill(EchoTheme.errorRed)
                    .frame(width: 8, height: 8)
                
                Text("LIVE SESSION")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(EchoTheme.errorRed)
                
                Spacer()
                
                Text(formatTime(appState.elapsedSeconds))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlate)
            }
            
 //Audio wavemeter bars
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
                        .frame(width: 3, height: max(6, CGFloat(appState.waveformBars[i]) * 36))
                }
            }
            .frame(height: 38)
            .padding(.vertical, 4)
            
 //Live transcript card
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("MEETING MODE")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                    Spacer()
                    if coordinator.chunkState == .transcribing {
                        Text("Transcribing…")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(EchoTheme.yellow)
                    }
                }
                
                let text = coordinator.currentTranscript.isEmpty ? "Listening for speech…" : coordinator.currentTranscript
                Text(text)
                    .font(.system(size: 11))
                    .foregroundColor(coordinator.currentTranscript.isEmpty ? EchoTheme.onWhiteSecondary : EchoTheme.onWhite)
                    .lineLimit(3)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(EchoTheme.white)
            )

 //Live Translation Toggle Row
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 11))
                    .foregroundColor(appState.config.translationEnabled ? EchoTheme.blue : EchoTheme.onSlateSecondary)
                Text("Live Translation (EN)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(EchoTheme.onSlate)
                if appState.config.translationEnabled {
                    Text("ACTIVE")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(EchoTheme.blue)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(EchoTheme.blueSoft)
                        )
                } else if !appState.supportsTranslation {
                    Text("REQUIRES MEDIUM")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundColor(EchoTheme.blue)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(EchoTheme.blueSoft)
                        )
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { appState.config.translationEnabled },
                    set: { _ in appState.toggleLiveTranslation() }
                ))
                .toggleStyle(.switch)
                .tint(EchoTheme.green)
                .scaleEffect(0.7)
                .labelsHidden()
            }
            .padding(.horizontal, 4)
            .help(appState.supportsTranslation ? "Toggle live English translation" : "Model cannot translate: toggle to switch to Whisper Medium or Large-v3")
            
 //Action buttons: Stop & Discard
            HStack(spacing: 8) {
                Button(action: {
                    appState.stopLiveStreaming()
                }) {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(EchoTheme.recordRedOnDark)
                            .frame(width: 8, height: 8)
                        Text("Stop & Save")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.12))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(EchoTheme.recordRedOnDark, lineWidth: 1.5)
                    )
                }
                .buttonStyle(FlatPressButtonStyle())
                
                Button(action: {
                    appState.cancelRecording()
                }) {
                    Text("Cancel")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(EchoTheme.onSlateSecondary)
                        .frame(width: 60)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.white.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
    }
    
 //MARK: - Recording State
    private var recordingBody: some View {
        VStack(spacing: 12) {
 //Timer row
            HStack(spacing: 6) {
                Circle()
                    .fill(EchoTheme.green)
                    .frame(width: 8, height: 8)
                
                Text(formatTime(appState.elapsedSeconds))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlate)
                
                Text("/")
                    .font(.system(size: 12))
                    .foregroundColor(EchoTheme.onSlateTertiary)
                
                Text(formatTime(appState.safetyCutoffSeconds))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.onSlateSecondary)
            }
            
            if case .recording(let mode, _) = appState.currentState {
                Text("Listening - \(HotkeyAction(outputMode: mode).buttonTitle)")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(EchoTheme.onSlate)
            } else {
                Text("Listening…")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(EchoTheme.onSlate)
            }
            
 //Live Waveform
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
                        .frame(width: 3, height: max(6, CGFloat(appState.waveformBars[i]) * 32))
                }
            }
            .frame(height: 36)
            
 //Actions
            HStack(spacing: 8) {
                Button(action: {
                    appState.stopRecording(mode: .clipboardCopy)
                }) {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Stop & Copy to Clipboard")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(EchoTheme.blue)
                    )
                }
                .buttonStyle(.plain)
                
                Button(action: {
                    appState.cancelRecording()
                }) {
                    Text("Cancel")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(EchoTheme.onSlate)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.white.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
    }
    
 //MARK: - Starting State
    private func startingBody(mode: AudioInputMode) -> some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: EchoTheme.blue))
                .scaleEffect(1.2)
            
            Text("Starting Live Stream…")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text(mode == .systemAudio ? "Connecting to System Audio Loopback" : "Initializing Microphone Capture")
                .font(.system(size: 11.5))
                .foregroundColor(EchoTheme.onSlateSecondary)
                .multilineTextAlignment(.center)
            
            Button(action: {
                appState.stopLiveStreaming()
            }) {
                Text("Cancel")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(EchoTheme.onSlateSecondary)
                    .frame(width: 70)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
    }

 //MARK: - Finalizing State
    private var finalizingBody: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: EchoTheme.yellow))
                .scaleEffect(1.2)
            
            Text("Finalizing Session…")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text("Flushing trailing audio and saving note")
                .font(.system(size: 11.5))
                .foregroundColor(EchoTheme.onSlateSecondary)
                .multilineTextAlignment(.center)
        }
    }

 //MARK: - Transcribing State
    private var transcribingBody: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: EchoTheme.yellow))
                .scaleEffect(1.2)
            
            Text("Transcribing on Metal GPU…")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text("Processing audio in RAM")
                .font(.system(size: 11.5))
                .foregroundColor(EchoTheme.onSlateSecondary)
        }
    }
    
 //MARK: - Error State
    private func errorBody(reason: String) -> some View {
 //Dismiss used to call
 //appState.toggleRecording(mode:.cursorPaste), which (a) silently started a
 //Meeting Mode session instead whenever that's the user's default - see
 //AppState.toggleRecording's doc comment - and (b) auto-retried a recording at all,
 //which author didn't want: Dismiss should clear the error and point at the fix, not
 //guess which kind of recording to attempt on the user's behalf.
        let suggestion = errorSuggestion(for: reason)

        return VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26))
                .foregroundColor(EchoTheme.errorRed)
            
            Text("Recording Notice")
                .font(.system(size: 13.5, weight: .bold))
                .foregroundColor(EchoTheme.onSlate)
            
            Text(reason)
                .font(.system(size: 11.5))
                .foregroundColor(EchoTheme.onSlateSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)

            if let suggestion = suggestion {
                Text(suggestion.tip)
                    .font(.system(size: 10.5))
                    .foregroundColor(EchoTheme.onSlateTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }

            HStack(spacing: 8) {
                Button(action: {
                    appState.dismissError()
                }) {
                    Text("Dismiss")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 90, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(EchoTheme.slate)
                        )
                }
                .buttonStyle(.plain)

                if let suggestion = suggestion, let actionTitle = suggestion.actionTitle, let action = suggestion.action {
                    Button(action: {
                        action()
                        appState.dismissError()
                    }) {
                        Text(actionTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(height: 24)
                            .padding(.horizontal, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(EchoTheme.blue)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

 ///Maps a DictationStateMachine `.error(reason)` message to a plain-language tip and,
 ///where there's a concrete fix, an action button - added alongside the Dismiss-behavior
 ///change above. `.error`'s payload is free-form text rather
 ///than a typed error enum (see DictationStateMachine.swift's 4 `currentState =.error(msg)`
 ///sites), so this matches by known prefix rather than exhaustively; an unmatched reason
 ///just shows Dismiss with no second button, same as before this change.
    private func errorSuggestion(for reason: String) -> (tip: String, actionTitle: String?, action: (() -> Void)?)? {
        if reason.hasPrefix("Microphone access is not granted") {
            return (
                tip: "Echo needs microphone access to record. Open System Settings and enable it for Echo under Privacy & Security.",
                actionTitle: "Open System Settings",
                action: { AudioCapture.openMicrophoneSettings() }
            )
        } else if reason.hasPrefix("WhisperEngine is not initialized") {
            return (
                tip: "No speech model is downloaded yet. Open Preferences to choose and download one.",
                actionTitle: "Open Preferences",
                action: { PreferencesWindowController.shared.showPreferences() }
            )
        } else if reason.hasPrefix("Failed to start audio capture") || reason.hasPrefix("Failed to start live streaming") {
            return (
                tip: "This is usually temporary. Try again in a moment, or check Microphone/System Audio permissions in Preferences.",
                actionTitle: nil,
                action: nil
            )
        }
        return nil
    }
    
    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

//MARK: - Visual Effect Blur Helper
public struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 16
        view.layer?.masksToBounds = true
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
