import SwiftUI

//MARK: - System & App Preferences Pane
public struct SystemAppPane: View {
    @ObservedObject var appState: AppState
    @State private var showResetConfirmation: Bool = false
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            preferenceSectionHeader("Startup & Behavior")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Launch Echo at Login",
                        subtitle: "Start background daemon automatically"
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.launchAtLogin },
                            set: { newVal in appState.updateConfig { $0.launchAtLogin = newVal } }
                        ), accessibilityLabel: "Launch Echo at Login")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Show in Dock",
                        subtitle: "Also show a Dock icon; clicking it opens the menu bar popover"
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.showDockIcon },
                            set: { newVal in appState.updateConfig { $0.showDockIcon = newVal } }
                        ), accessibilityLabel: "Show in Dock")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Play Sound on Start / Stop",
                        subtitle: "Subtle sub-100ms audio cues"
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.soundCuesEnabled },
                            set: { newVal in appState.updateConfig { $0.soundCuesEnabled = newVal } }
                        ), accessibilityLabel: "Play Sound on Start / Stop")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Show Floating Recording HUD",
                        subtitle: "Always-on-top Echo Pill overlay during recording"
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.hudEnabled },
                            set: { newVal in appState.updateConfig { $0.hudEnabled = newVal } }
                        ), accessibilityLabel: "Show Floating Recording HUD")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Keep Menu Window Open (Pin)",
                        subtitle: "Stay visible on screen instead of auto-hiding when clicking away"
                    ) {
                        EchoSwitch(isOn: Binding(
                            get: { appState.config.keepMenuOpen },
                            set: { newVal in appState.updateConfig { $0.keepMenuOpen = newVal } }
                        ), accessibilityLabel: "Keep Menu Window Open (Pin)")
                    }
                }
            }
            
            preferenceSectionHeader("Hardware Acceleration")
            preferenceCard {
                preferenceSettingRow(
                    title: "Neural Engine Encoder Offload",
                    subtitle: appState.currentState == .idle
                        ? "Offloads acoustic encoder to Apple Neural Engine (ANE) to save GPU power and reduce heat. Automatically falls back to Metal GPU if unavailable."
                        : "Hardware acceleration cannot be changed while recording or transcribing."
                ) {
                    let preferences = NeuralEnginePreference.allCases
                    let currentIdx = preferences.firstIndex(of: appState.config.neuralEngineEncoder) ?? 0
                    EchoDropdownPicker(
                        items: preferences.map { EchoDropdownOption(title: $0.displayName) },
                        selectedIndex: currentIdx,
                        onChange: { idx in
                            guard idx >= 0 && idx < preferences.count else { return }
                            let selected = preferences[idx]
                            appState.updateConfig { $0.neuralEngineEncoder = selected }
                        }
                    )
                    .frame(width: 220)
                    .disabled(appState.currentState != .idle)
                    .opacity(appState.currentState == .idle ? 1.0 : 0.5)
                }
            }
            
            preferenceSectionHeader("Privacy Logs")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Transcript Safety Log",
                        subtitle: "A private, on-device text backup of words you dictated"
                    ) {
                        Button("Open") {
                            appState.openTranscriptLog()
                        }
                        .buttonStyle(EchoActionButtonStyle.green(size: .small))
                        .help("Open your private transcript log file")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Activity & Diagnostic Log",
                        subtitle: "App performance and technical errors"
                    ) {
                        Button("Open") {
                            appState.openActivityLog()
                        }
                        .buttonStyle(EchoActionButtonStyle.green(size: .small))
                        .help("Open technical activity log file")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Logs Folder",
                        subtitle: "Folder on your Mac where app logs are stored"
                    ) {
                        preferenceFolderButton(help: "Open logs folder in Finder") {
                            appState.openLogsFolder()
                        }
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Diagnostics Bundle",
                        subtitle: "Creates a zip of error logs to send for help (never includes your voice or transcripts)"
                    ) {
                        Button("Generate") {
                            appState.exportDiagnostics()
                        }
                        .buttonStyle(EchoActionButtonStyle.green(size: .small))
                        .help("Generate a support diagnostics zip file on your Desktop")
                    }
                }
            }
            
            preferenceSectionHeader("Onboarding & First-Run")
            preferenceCard {
                preferenceSettingRow(
                    title: "Re-run Onboarding Setup",
                    subtitle: "Launch the initial welcome setup guide, permissions check, and voice engine setup"
                ) {
                    Button("Launch Setup") {
                        OnboardingWindowController.shared.showOnboarding()
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                }
            }
            
            preferenceSectionHeader("Reset Settings")
            preferenceCard {
                preferenceSettingRow(
                    title: "Reset All Settings",
                    subtitle: "Restores factory shortcuts, models, folders, and preferences"
                ) {
                    HStack(spacing: 6) {
                        preferenceFolderButton(help: "Open config file location in Finder (~/Library/Application Support/ProjectEcho)") {
                            appState.revealConfigFile()
                        }
                        
                        Button("Reset to Defaults") {
                            showResetConfirmation = true
                        }
                        .buttonStyle(EchoActionButtonStyle.green(size: .small))
                    }
                }
            }
        }
        .alert("Reset All Settings to Defaults?", isPresented: $showResetConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset to Defaults", role: .destructive) {
                appState.resetConfigToDefaults()
            }
        } message: {
            Text("This will wipe all custom configurations and restore Echo to factory defaults. Your saved dictation logs will not be deleted.")
        }
    }
}
