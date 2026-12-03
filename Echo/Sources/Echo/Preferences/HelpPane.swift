import SwiftUI

//MARK: - Help Preferences Pane
public struct HelpPane: View {
    @ObservedObject var appState: AppState
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            preferenceSectionHeader("Dictation vs Meeting Mode")
            preferenceCard {
                VStack(spacing: 0) {
 //Mode 1: Push-to-Talk (Everyday Dictation)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text.fill")
                                .font(.system(size: 14))
                                .foregroundColor(EchoTheme.green)
                            Text("Push-to-Talk (Everyday Dictation)")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(EchoTheme.onWhite)
                            Spacer()
                            Text("Default")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(EchoTheme.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(EchoTheme.green.opacity(0.12))
                                .cornerRadius(4)
                        }
                        
                        Text("Buffers continuous audio in memory while holding or toggling your shortcut, then processes the complete recording upon release. High-accuracy text pastes directly at your current text caret.")
                            .font(.system(size: 11))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                        
                        HStack(spacing: 12) {
                            Label("Best for: Emails, Slack, notes", systemImage: "checkmark.circle")
                            Label("Latency: Post-release batch", systemImage: "timer")
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(EchoTheme.onWhiteTertiary)
                    }
                    .padding(12)
                    
                    preferenceRowDivider
                    
 //Mode 2: Meeting Mode (Continuous Live Streaming)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform.path")
                                .font(.system(size: 14))
                                .foregroundColor(EchoTheme.blue)
                            Text("Meeting Mode (Continuous Live Streaming)")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(EchoTheme.onWhite)
                            Spacer()
                            Text("Streaming")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(EchoTheme.blue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(EchoTheme.blue.opacity(0.12))
                                .cornerRadius(4)
                        }
                        
                        Text("Continuously processes audio in rolling 2 to 3 second windows. Words stream to a floating teleprompter drawer in real time with near-instant stop latency, minimal memory growth, and optional live translation.")
                            .font(.system(size: 11))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                        
                        HStack(spacing: 12) {
                            Label("Best for: Meetings, depositions, audio loopback", systemImage: "checkmark.circle")
                            Label("Latency: 2-3s rolling real time", systemImage: "bolt.fill")
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(EchoTheme.onWhiteTertiary)
                    }
                    .padding(12)
                }
            }
            
            preferenceSectionHeader("Whisper Transformer Architecture")
            preferenceCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "cpu")
                            .font(.system(size: 12))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                        Text("30-Second Attention Window")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(EchoTheme.onWhite)
                        Spacer()
                        Link("Learn more", destination: URL(string: "https://github.com/iamahungrymoose/echo#why-long-recordings-feel-different-in-each-mode")!)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(EchoTheme.blue)
                    }
                    
                    Text("Whisper processes audio in fixed 30-second acoustic windows. In Meeting Mode, Echo streams continuously via a rolling buffer so your Mac transcribes while you speak.")
                        .font(.system(size: 11))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
            }
            
            preferenceSectionHeader("Audio Input Sources")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Microphone",
                        subtitle: "Captures your physical microphone. Audio is held strictly in local memory and is never transmitted off your Mac."
                    ) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 13))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRowCustom(
                        title: {
                            HStack(spacing: 6) {
                                Text("Computer Audio (System Audio Loopback)")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(EchoTheme.onWhite)
                                Link("Learn more", destination: URL(string: "https://github.com/iamahungrymoose/echo#system-audio-capture-loopback")!)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(EchoTheme.blue)
                            }
                        },
                        subtitle: "Echo can capture what's playing on your Mac from YouTube, Zoom, or media players without third-party audio drivers or virtual cables."
                    ) {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 13))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                    }
                }
            }
            
            preferenceSectionHeader("Global Shortcut Cheat Sheet")
            preferenceCard {
                VStack(spacing: 0) {
                    preferenceSettingRow(
                        title: "Primary Shortcut (Default: Cmd+Shift+D)",
                        subtitle: "Starts recording. Stopping pastes transcribed text directly at your active cursor caret."
                    ) {
                        preferenceKeyBadge(appState.config.isPrimaryShortcutBound ? appState.config.primaryShortcut : "Disabled")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Secondary Shortcut (Default: Cmd+Shift+G)",
                        subtitle: "Starts recording. Stopping saves formatted Markdown transcript to your configured Inbox folder."
                    ) {
                        preferenceKeyBadge(appState.config.isSecondaryShortcutBound ? appState.config.secondaryShortcut : "Disabled")
                    }
                    
                    preferenceRowDivider
                    
                    preferenceSettingRow(
                        title: "Menu Bar & Dock Icon",
                        subtitle: "Click the menu bar waveform to toggle dictation, view live sessions, or access settings."
                    ) {
                        Image(systemName: "menubar.arrow.up.rectangle")
                            .font(.system(size: 13))
                            .foregroundColor(EchoTheme.onWhiteSecondary)
                    }
                }
            }
        }
    }
}
