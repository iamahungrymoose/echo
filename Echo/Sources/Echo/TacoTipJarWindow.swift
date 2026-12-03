import SwiftUI
import AppKit

///Panel subclass intercepting standard shortcuts (Cmd+Q to quit app, Cmd+W to close).
public final class TipJarPanel: NSPanel {
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command && event.charactersIgnoringModifiers == "q" {
 //this called NSApp.terminate(nil) directly,
 //which goes through the OS-standard applicationWillTerminate path -
 //functionally fine (executeCoreSubsystemShutdown still runs), but
 //skips the graceful-shutdown overlay ("Unregistering global
 //shortcuts...", etc.) that every other quit path (menu bar Quit,
 //Cmd+Q from Preferences, Ctrl+C/SIGTERM) goes through via
 //performGracefulShutdown. Same commit's PreferencesWindow.onQuit
 //already called performGracefulShutdown - this was the one path left
 //using the OS default instead, despite the commit message calling
 //both "graceful." Matched to the same path for a consistent quit
 //experience regardless of which window is frontmost.
            performGracefulShutdown("Cmd+Q from Tip Jar")
            return true
        }
        if flags == .command && event.charactersIgnoringModifiers == "w" {
            self.performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

///Floating Tip Jar window for supporting author Project Echo development.
@MainActor
public final class TacoTipJarWindowController: NSWindowController {
    public static let shared = TacoTipJarWindowController()
    
    public init() {
        let panel = TipJarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 490),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        
        panel.title = "Buy me a taco? 🌮"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.contentViewController = NSHostingController(rootView: TacoTipJarView())
        panel.center()
        
        super.init(window: panel)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func show() {
        guard let window = self.window else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
final class TacoTipJarViewModel: ObservableObject {
    @Published var copiedBtc: Bool = false
    @Published var copiedEth: Bool = false
    @Published var tacoScale: CGFloat = 1.0
    private(set) var tacoClickCount: Int = 0
    
    var onEasterEggTriggered: (() -> Void)? = {
        if let url = URL(string: "https://www.tacobell.com/") {
            NSWorkspace.shared.open(url)
        }
    }
    
    func crunch() {
        TacoSoundPlayer.shared.playCrunch()
        withAnimation(.spring(response: 0.2, dampingFraction: 0.4)) {
            tacoScale = 1.35
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) {
                self.tacoScale = 1.0
            }
        }
        
        tacoClickCount += 1
        if tacoClickCount >= 10 {
            tacoClickCount = 0
            onEasterEggTriggered?()
        }
    }
    
    func copyBtc() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(TacoTipJarView.btcAddress, forType: .string)
        copiedBtc = true
        TacoSoundPlayer.shared.playCrunch()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            self.copiedBtc = false
        }
    }
    
    func copyEth() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(TacoTipJarView.ethAddress, forType: .string)
        copiedEth = true
        TacoSoundPlayer.shared.playCrunch()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            self.copiedEth = false
        }
    }
}

@MainActor
public struct TacoTipJarView: View {
    @StateObject private var model = TacoTipJarViewModel()
    
 //Live tip jar addresses for author Project Echo development
    public static let btcAddress = "3BgjDKfBk4xFgnrWdLpt7cBDkX928aptXn"
    public static let ethAddress = "0x3d06AD6C1fc8059eD2b840a28F36487a4d789a57"
    
    public init() {}
    
    public var body: some View {
        VStack(spacing: 16) {
 //Interactive Crunch Taco Header
            Button(action: {
                model.crunch()
            }) {
                VStack(spacing: 4) {
                    Text("🌮")
                        .font(.system(size: 64))
                        .scaleEffect(model.tacoScale)
                    
                    Text("Click taco for crunch! 🔊")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(EchoTheme.green)
                }
            }
            .buttonStyle(.plain)
            .help("Click to crunch!")
            
            VStack(spacing: 4) {
                Text("Buy me a taco?")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(EchoTheme.onWhite)
                
                Text("Fuel local, on-device dictation on Apple Silicon.")
                    .font(.system(size: 11))
                    .foregroundColor(EchoTheme.onWhiteSecondary)
                    .multilineTextAlignment(.center)
            }
            
 //Wallets Card
            VStack(spacing: 10) {
                HStack {
                    Text("Wallets")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(EchoTheme.onWhiteTertiary)
                    Spacer()
                }
                
 //Bitcoin Row
                walletRow(
                    network: "Bitcoin (BTC)",
                    address: Self.btcAddress,
                    isCopied: model.copiedBtc,
                    accessibilityLabel: "Copy Bitcoin address",
                    onCopy: {
                        model.copyBtc()
                    }
                )
                
 //Ethereum Row
                walletRow(
                    network: "Ethereum (ETH)",
                    address: Self.ethAddress,
                    isCopied: model.copiedEth,
                    accessibilityLabel: "Copy Ethereum address",
                    onCopy: {
                        model.copyEth()
                    }
                )
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0).opacity(0.04))
            )
            .padding(.horizontal, 8)
            
 //Warm Note
            HStack(spacing: 6) {
                Text("Thank you for supporting Echo! 😊")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(EchoTheme.onWhiteSecondary)
            }
            .padding(.bottom, 6)
        }
        .padding(16)
        .frame(width: 400, height: 490)
        .background(EchoTheme.white)
    }
    
    private func walletRow(
        network: String,
        address: String,
        isCopied: Bool,
        accessibilityLabel: String,
        onCopy: @escaping () -> Void
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(network)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(EchoTheme.onWhite)
                Text(address)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(EchoTheme.onWhiteSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            
            Spacer()
            
            Button(action: onCopy) {
                HStack(spacing: 4) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10))
                    Text(isCopied ? "Copied!" : "Copy")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(EchoActionButtonStyle.green(size: .small))
            .accessibilityLabel(accessibilityLabel)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(EchoTheme.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(EchoTheme.lineOnWhite, lineWidth: 1)
        )
    }
}
