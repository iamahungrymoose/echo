import SwiftUI
import AppKit

//MARK: - About Preferences Pane
public struct AboutPane: View {
    public init() {}
    
    public var body: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(EchoTheme.slate)
                    .frame(width: 52, height: 52)
                Image(systemName: "waveform.badge.mic")
                    .font(.system(size: 25))
                    .foregroundColor(EchoTheme.onSlate)
            }
            .padding(.top, 2)
            
            VStack(spacing: 2) {
                Text("Project Echo")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(EchoTheme.onWhite)
                
                Text(AppConfig.fullVersionString)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(EchoTheme.onWhiteSecondary)
            }
            
            Text("100% On-Device Dictation for macOS\nZero Cloud • Zero Telemetry • Apple Silicon Metal GPU Accelerated")
                .font(.system(size: 11))
                .foregroundColor(EchoTheme.onWhiteSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2.5)
                .padding(.horizontal, 16)
            
 //Connect & Social Links
            VStack(spacing: 6) {
                Text("CONNECT WITH DON")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(EchoTheme.onWhiteTertiary)
                
                HStack(spacing: 8) {
 //Twitter / X Link
                    Button(action: {
                        if let url = URL(string: "https://x.com/iamahungrymoose") {
                            NSWorkspace.shared.open(url)
                        }
                    }) {
                        HStack(spacing: 5) {
                            Image(systemName: "bird.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.white)
                            Text("Twitter")
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                    
 //Bluesky Link
                    Button(action: {
                        if let url = URL(string: "https://bsky.app/profile/iamahungrymoose.bsky.social") {
                            NSWorkspace.shared.open(url)
                        }
                    }) {
                        HStack(spacing: 5) {
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.white)
                            Text("Bsky")
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                    
 //Email Link
                    Button(action: {
                        if let url = URL(string: "mailto:email@donnvo.com") {
                            NSWorkspace.shared.open(url)
                        }
                    }) {
                        HStack(spacing: 5) {
                            Image(systemName: "envelope.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.white)
                            Text("Email")
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(EchoActionButtonStyle.green(size: .small))
                }
            }
            
            Divider().padding(.horizontal, 20)
            
 //Buy Me a Taco & GitHub Section 🌮
            VStack(spacing: 10) {
                Text("SUPPORT DEVELOPMENT")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(EchoTheme.onWhiteTertiary)
                
                Button(action: {
                    TacoSoundPlayer.shared.playCrunch()
                    TacoTipJarWindowController.shared.show()
                }) {
                    HStack(spacing: 6) {
                        Text("Buy me a taco?")
                            .font(.system(size: 12, weight: .bold))
                        Text("🌮")
                            .font(.system(size: 14))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(EchoTheme.green)
                    )
                    .foregroundColor(.white)
                    .shadow(color: EchoTheme.green.opacity(0.35), radius: 2, x: 0, y: 1)
                }
                .buttonStyle(.plain)
                .help("Click for taco crunch & tip jar!")
                
                Button(action: {
                    if let url = URL(string: "https://github.com/iamahungrymoose/echo") {
                        NSWorkspace.shared.open(url)
                    }
                }) {
                    Text("View Project on GitHub")
                }
                .buttonStyle(EchoActionButtonStyle.green(size: .small))
            }
            
            Divider().padding(.horizontal, 20)
            
 //Credits & Acknowledgments Card
            VStack(spacing: 6) {
                Text("CREDITS & ACKNOWLEDGMENTS")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(EchoTheme.onWhiteTertiary)
                
                VStack(spacing: 4) {
                    Text("• whisper.cpp: Georgi Gerganov & open-source community for the high-performance Metal transcription engine")
                        .font(.system(size: 10.5))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                        .multilineTextAlignment(.center)
                    
                    Text("• Kotoba-Whisper v2.0: Kotoba Technologies, Inc. (Apache 2.0)")
                        .font(.system(size: 10.5))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                        .multilineTextAlignment(.center)
                    
                    Text("• KeyboardShortcuts by Sindre Sorhus (MIT)")
                        .font(.system(size: 10.5))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                        .multilineTextAlignment(.center)
                    
                    Text("• FluidAudio: FluidInference (Apache 2.0) with NVIDIA Nemotron 3 Diarization (OpenMDW 1.1) for on-device Apple Silicon diarization")
                        .font(.system(size: 10.5))
                        .foregroundColor(EchoTheme.onWhiteSecondary)
                        .multilineTextAlignment(.center)
                    
                    HStack(spacing: 4) {
                        Text("❤️ Thanks Mom!")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(EchoTheme.green)
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 6)

            Button(action: { openAcknowledgements() }) {
                HStack(spacing: 5) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11))
                    Text("Third-Party Notices & Licenses")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(EchoActionButtonStyle.slate(size: .small))
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
    }

    private func openAcknowledgements() {
        if let bundleURL = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") {
            NSWorkspace.shared.open(bundleURL)
        } else {
            AppLogger.shared.warn("THIRD_PARTY_NOTICES.md not found in application bundle.", subsystem: "PreferencesView")
        }
    }
}
