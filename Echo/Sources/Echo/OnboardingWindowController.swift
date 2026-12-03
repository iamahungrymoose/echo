import AppKit
import SwiftUI

///Custom NSWindow for the Onboarding wizard with standard shortcut interception (Cmd+Q / Cmd+W).
public final class OnboardingWindow: NSWindow {
    public var onQuit: (() -> Void)?
    
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command && event.charactersIgnoringModifiers == "q" {
            if let onQuit = onQuit {
                onQuit()
            } else {
                NSApp.terminate(nil)
            }
            return true
        }
        if flags == .command && event.charactersIgnoringModifiers == "w" {
            self.performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

///Manages presentation and lifecycle of the first-run Onboarding window.
@MainActor
public final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = OnboardingWindowController()
    
    private let appState: AppState
    public var onQuit: (() -> Void)? {
        get { (window as? OnboardingWindow)?.onQuit }
        set { (window as? OnboardingWindow)?.onQuit = newValue }
    }
    public var onFinish: (() -> Void)?
    
    public convenience init() {
        self.init(appState: .shared)
    }
    
    public init(appState: AppState) {
        self.appState = appState
        
        let window = OnboardingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 530),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        
        window.title = "Welcome to Project Echo"
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.center()
        
        super.init(window: window)
        window.delegate = self
        
        self.onQuit = { [weak self] in
            guard let self = self, let win = self.window else {
                NSApp.terminate(nil)
                return
            }
            if self.windowShouldClose(win) {
                NSApp.terminate(nil)
            }
        }
        
        let onboardingView = OnboardingView(appState: appState) { [weak self] in
            self?.closeOnboarding()
            self?.onFinish?()
        }
        window.contentViewController = NSHostingController(rootView: onboardingView)
    }
    
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if ModelDownloader.shared.isDownloading {
            let alert = NSAlert()
            alert.messageText = "Setup is still running"
            alert.informativeText = "A model download is currently in progress. If you quit now, setup will be incomplete. Do you want to stop and quit setup?"
            alert.addButton(withTitle: "Keep Going")
            alert.addButton(withTitle: "Stop and Quit Setup")
            alert.alertStyle = .warning
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                ModelDownloader.shared.cancelDownload(purgeResumeData: false)
                return true
            }
            return false
        }
        return true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
 ///Display the Onboarding window and bring Echo to the foreground.
    public func showOnboarding() {
        guard let window = self.window else { return }
        
 //Re-inject the view in case appState changed
        let onboardingView = OnboardingView(appState: appState) { [weak self] in
            self?.closeOnboarding()
            self?.onFinish?()
        }
        window.contentViewController = NSHostingController(rootView: onboardingView)
        
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    
 ///Closes the onboarding window.
    public func closeOnboarding() {
        window?.orderOut(nil)
    }
}
