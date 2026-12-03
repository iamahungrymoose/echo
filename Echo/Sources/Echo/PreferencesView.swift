import SwiftUI
import AppKit

public enum PreferencesTab: String, CaseIterable, Identifiable {
    case general = "General"
    case voiceAudio = "Voice & Audio"
    case systemApp = "System & App"
    case help = "Help"
    case about = "About"
    
    public var id: String { rawValue }
    
    public var iconName: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .voiceAudio: return "mic.fill"
        case .systemApp: return "gearshape.2.fill"
        case .help: return "questionmark.circle.fill"
        case .about: return "info.circle.fill"
        }
    }
}

//MARK: - Preferences Main View
public struct PreferencesView: View {
    @ObservedObject var appState: AppState
    @State private var selectedTab: PreferencesTab = .general
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        HStack(spacing: 0) {
 //Sidebar (Slate Chrome)
            sidebarView
                .frame(width: 166)
                .background(EchoTheme.slate)
            
            Divider()
                .background(Color.black.opacity(0.15))
            
 //Content Pane (White Content Surface)
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 15) {
                    switch selectedTab {
                    case .general:
                        GeneralPane(appState: appState)
                    case .voiceAudio:
                        VoiceAudioPane(appState: appState)
                    case .systemApp:
                        SystemAppPane(appState: appState)
                    case .help:
                        HelpPane(appState: appState)
                    case .about:
                        AboutPane()
                    }
                }
                .padding(18)
                .background(ThemedScrollViewScroller())
            }
            .background(EchoTheme.white)
        }
        .frame(width: 635, height: 485)
    }
    
 //MARK: - Sidebar
    private var sidebarView: some View {
        VStack(spacing: 3) {
 //Top App Identifier
            HStack(spacing: 7) {
                Image(systemName: "waveform.badge.mic")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(EchoTheme.onSlate)
                Text("Echo")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(EchoTheme.onSlate)
                Spacer()
            }
            .padding(.horizontal, 13)
            .padding(.top, 13)
            .padding(.bottom, 6)
            
            ForEach(PreferencesTab.allCases) { tab in
                Button(action: { selectedTab = tab }) {
                    HStack(spacing: 7) {
                        Image(systemName: tab.iconName)
                            .font(.system(size: 12.5))
                            .frame(width: 16)
                        Text(tab.rawValue)
                            .font(.system(size: 12.5, weight: selectedTab == tab ? .semibold : .regular))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer()
                    }
                    .foregroundColor(selectedTab == tab ? EchoTheme.onSlate : EchoTheme.onSlateSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 31)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(selectedTab == tab ? Color.white.opacity(0.14) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
            }
            
            Spacer()
        }
        .padding(.top, 4)
    }
}
