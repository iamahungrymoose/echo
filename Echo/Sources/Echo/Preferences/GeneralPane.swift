import SwiftUI
import AppKit

//MARK: - General Preferences Pane
public struct GeneralPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var hotkeyRecorder = HotkeyRecorder.shared
    @State private var showLiveStreamingInfoPopover: Bool = false
    @State private var showUnbindHotkeysConfirmation: Bool = false
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            preferenceSectionHeader("Dictation Cutoff")
            preferenceCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Text("10s")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                        
                        EchoSlider(
                            value: Binding(
                                get: { appState.config.maxRecordSeconds },
                                set: { newVal in
                                    appState.updateConfig { $0.maxRecordSeconds = min(max(newVal, 10.0), 600.0) }
                                }
                            ),
                            range: 10...600,
                            step: 5,
                            warningThreshold: 300.0,
                            warningColor: EchoTheme.errorRed,
                            accessibilityLabel: "Dictation duration cutoff"
                        )
                        
                        Text("10m")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                    }
                    
                    HStack {
                        if appState.config.maxRecordSeconds > 300.0 {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10))
                                    .foregroundColor(EchoTheme.errorRed)
                                Text("Extended Push-to-Talk")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(EchoTheme.errorRed)
                            }
                        }
                        Spacer()
                        Text("Cutoff: \(formatTime(appState.config.maxRecordSeconds))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(EchoTheme.onWhiteTertiary)
                    }
                    
                    Text(dictationCutoffNote)
                        .font(.system(size: 10.5))
                        .foregroundColor(EchoTheme.onWhiteTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    
                    if appState.config.maxRecordSeconds > 300.0 {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(EchoTheme.errorRed)
                            
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Long-Form Batch Notice")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(EchoTheme.onWhite)
                                
                                Text("Recordings over 5 minutes take longer to transcribe after stopping. For extended sessions, Meeting Mode (Continuous Streaming) processes audio continuously in real time with near-instant stop latency.")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(EchoTheme.onWhiteSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(10)
                        .background(EchoTheme.errorRed.opacity(0.06))
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(EchoTheme.errorRed.opacity(0.25), lineWidth: 1)
                        )
                    }
                }
                .padding(12)
            }
            
            preferenceSectionHeader("Hotkeys")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Primary hotkey",
                        subtitle: hotkeySubtitle(for: .primary, default: "Press to start, press again to stop")
                    ) {
                        hotkeyRecorderControl(for: .primary)
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRowCustom(
                        title: {
                            HStack(spacing: 4) {
                                Text("Primary does")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(EchoTheme.onWhite)

                                Button(action: { showLiveStreamingInfoPopover.toggle() }) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 12))
                                        .foregroundColor(EchoTheme.onWhiteSecondary)
                                }
                                .buttonStyle(.plain)
                                .popover(isPresented: $showLiveStreamingInfoPopover) {
                                    Text("Meeting Mode is made for meetings, lectures, and long-form dictation. Sessions can run for up to 4 to 5 hours at a time (1 to 4 hours is the sweet spot). When assigned, your shortcut starts live transcribing automatically. Low battery or low disk space can also end a session early, so 5 hours is not a guarantee.")
                                        .font(.system(size: 11))
                                        .padding(12)
                                        .frame(width: 280)
                                }
                                .help("About Meeting Mode")
                            }
                        },
                        subtitle: appState.config.primaryAction == .meetingMode
                            ? "Live transcribing for meetings & lectures (up to 4-5 hours)"
                            : "Action triggered by your primary shortcut and menu bar"
                    ) {
                        hotkeyActionPicker(selected: appState.config.primaryAction) { action in
                            appState.updateConfig { $0.primaryAction = action }
                        }
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Secondary hotkey",
                        subtitle: hotkeySubtitle(for: .secondary, default: "Ignored while a Meeting Mode session is running")
                    ) {
                        hotkeyRecorderControl(for: .secondary)
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Secondary does",
                        subtitle: {
                            if appState.config.secondaryAction == appState.config.primaryAction {
                                HStack(spacing: 4) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 10))
                                        .foregroundColor(EchoTheme.yellow)
                                    Text("Both hotkeys trigger the same action")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundColor(EchoTheme.yellow)
                                }
                            } else {
                                Text("Pick what this key does without changing your primary")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(EchoTheme.onWhiteTertiary)
                            }
                        }
                    ) {
                        hotkeyActionPicker(selected: appState.config.secondaryAction) { action in
                            appState.updateConfig { $0.secondaryAction = action }
                        }
                    }
                    
                    preferenceRowDivider
                    
                    HStack {
                        Button("Reset to Defaults") {
                            appState.updateConfig { cfg in
                                cfg.primaryShortcut = AppConfig.default.primaryShortcut
                                cfg.secondaryShortcut = AppConfig.default.secondaryShortcut
                            }
                        }
                        .buttonStyle(EchoActionButtonStyle.slate(size: .small))
                        .help("Reset hotkeys to Command+Shift+D and Command+Shift+G")
                        
                        Spacer()
                        
                        Button("Unbind Hotkeys") {
                            showUnbindHotkeysConfirmation = true
                        }
                        .buttonStyle(EchoActionButtonStyle.slate(size: .small))
                        .disabled(!appState.config.isPrimaryShortcutBound && !appState.config.isSecondaryShortcutBound)
                        .help("Unbind and disable all global hotkeys")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            
            preferenceSectionHeader("Inbox Dump Folder")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: appState.config.inboxDumpPath,
                        subtitle: "Target folder for Live Meeting sessions, audio archives, and inbox notes"
                    ) {
                        HStack(spacing: 6) {
                            preferenceFolderButton(help: "Reveal target folder in Finder") {
                                revealInboxFolder()
                            }
                            
                            Button("Choose") {
                                chooseInboxFolder()
                            }
                            .buttonStyle(EchoActionButtonStyle.green(size: .small))
                        }
                    }
                    
                    preferenceRowDivider
                    
                    HStack(spacing: 8) {
                        Text("Presets:")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                        
                        ForEach(AppConfig.presetInboxDumpPaths, id: \.self) { path in
                            presetButton(path)
                        }
                        
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
        }
        .alert("Unbind All Hotkeys?", isPresented: $showUnbindHotkeysConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Unbind Hotkeys", role: .destructive) {
                hotkeyRecorder.unbindAll()
            }
        } message: {
            Text("This clears both your primary and secondary global shortcuts. Echo won't respond to any hotkey until you assign new ones here in Preferences.")
        }
    }
    
 //MARK: - Hotkey Recorder Helpers
    private func hotkeyActionPicker(selected: HotkeyAction, onChange: @escaping (HotkeyAction) -> Void) -> some View {
        let actions = HotkeyAction.allCases
        return EchoDropdownPicker(
            items: actions.map { EchoDropdownOption(title: $0.title, systemImageName: $0.systemImageName) },
            selectedIndex: actions.firstIndex(of: selected) ?? 0,
            onChange: { idx in
                guard idx >= 0 && idx < actions.count else { return }
                onChange(actions[idx])
            }
        )
        .frame(width: 210)
    }

    @ViewBuilder
    private func hotkeyRecorderControl(for target: HotkeyTarget) -> some View {
        if hotkeyRecorder.activeTarget == target {
            HStack(spacing: 6) {
                Text("Listening…")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(EchoTheme.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(EchoTheme.green, lineWidth: 1.5)
                    )
                
                Button(action: { hotkeyRecorder.cancelRecording() }) {
                    Image(systemName: "xmark.circle")
                        .font(.system(size: 13))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                }
                .buttonStyle(.plain)
                .help("Cancel recording (Esc)")
            }
        } else {
            let isBound = (target == .primary) ? appState.config.isPrimaryShortcutBound : appState.config.isSecondaryShortcutBound
            let shortcutText = (target == .primary) ? appState.config.primaryShortcut : appState.config.secondaryShortcut
            
            HStack(spacing: 6) {
                Button(action: { hotkeyRecorder.beginRecording(target) }) {
                    if isBound {
                        preferenceKeyBadge(shortcutText)
                    } else {
                        preferenceUnboundKeyBadge("Disabled")
                    }
                }
                .buttonStyle(.plain)
                .help(isBound ? "Click, then press a new key combination (or Delete to unbind)" : "Click to record and assign a key combination")
                
                if isBound {
                    Button(action: { hotkeyRecorder.unbind(target) }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(EchoTheme.onWhiteSecondary.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help("Unbind shortcut (disables this hotkey)")
                }
            }
        }
    }
    
    private func hotkeySubtitle(for target: HotkeyTarget, default fallback: String) -> String {
        if hotkeyRecorder.activeTarget == target {
            return hotkeyRecorder.errorMessage ?? "Press a new key combination… (Delete to unbind, Esc to cancel)"
        }
        let isBound = (target == .primary) ? appState.config.isPrimaryShortcutBound : appState.config.isSecondaryShortcutBound
        if !isBound {
            return "Shortcut disabled (trigger via menu bar or dock)"
        }
        return fallback
    }
    
    private func chooseInboxFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Inbox Folder"
        if panel.runModal() == .OK, let url = panel.url {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            appState.updateConfig { $0.inboxDumpPath = url.path }
        }
    }
    
    private func revealInboxFolder() {
        let path = appState.config.resolvedInboxDumpPath
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }
    
    private func isPresetSelected(_ path: String) -> Bool {
        let current = appState.config.inboxDumpPath
        if current == path { return true }
        let resolvedCurrent = appState.config.resolvedInboxDumpPath
        let resolvedPreset = NSString(string: path).expandingTildeInPath
        return resolvedCurrent == resolvedPreset
    }
    
    private func presetButton(_ path: String) -> some View {
        Button(path) {
            let expanded = NSString(string: path).expandingTildeInPath
            try? FileManager.default.createDirectory(atPath: expanded, withIntermediateDirectories: true, attributes: nil)
            appState.updateConfig { $0.inboxDumpPath = path }
        }
        .buttonStyle(isPresetSelected(path) ? EchoActionButtonStyle.green(size: .mini) : EchoActionButtonStyle.slate(size: .mini))
    }
    
 ///The cutoff belongs to the Dictate actions. Meeting Mode has none, so it must not hide or change this setting.
    private var dictationCutoffNote: String {
        let config = appState.config
        return [config.primaryAction, config.secondaryAction].contains { $0 != .meetingMode }
            ? "Applies to every hotkey set to a Dictate action. Meeting Mode has no cutoff and runs until you stop it."
            : "Both hotkeys are Meeting Mode, which has no cutoff. This only applies once a hotkey is set to Dictate."
    }

    private func formatTime(_ time: Double) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
