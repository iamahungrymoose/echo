import AppKit
import SwiftUI

///Custom NSWindow for Preferences intercepting standard key equivalents
///(Cmd+Q to quit the application, Cmd+W to close) even in accessory/agent mode.
public final class PreferencesWindow: NSWindow {
    public var onQuit: (() -> Void)?
    
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command && event.charactersIgnoringModifiers == "q" {
            if HotkeyRecorder.shared.activeTarget == nil {
                if let onQuit = onQuit {
                    onQuit()
                } else {
                    NSApp.terminate(nil)
                }
                return true
            }
        }
        if flags == .command && event.charactersIgnoringModifiers == "w" {
            if HotkeyRecorder.shared.activeTarget == nil {
                self.performClose(nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

///Window controller for the Echo Preferences window.
///Implements a singleton-style presentation so only one preferences window is open at a time.
@MainActor
public final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = PreferencesWindowController()
    
    private let appState: AppState
    
    public var onQuit: (() -> Void)? {
        get { (window as? PreferencesWindow)?.onQuit }
        set { (window as? PreferencesWindow)?.onQuit = newValue }
    }
    
    public convenience init() {
        self.init(appState: .shared)
    }
    
    public init(appState: AppState) {
        self.appState = appState
        
        let targetWidth: CGFloat = 635
        let targetHeight: CGFloat = 485
        
        let window = PreferencesWindow(
            contentRect: NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        
        window.title = "Echo Preferences"
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: targetWidth, height: targetHeight)
        window.setFrameAutosaveName("EchoPreferencesWindow")
        window.setContentSize(NSSize(width: targetWidth, height: targetHeight))
        window.contentViewController = NSHostingController(rootView: PreferencesView(appState: appState))
        window.center()
        
        super.init(window: window)
        window.delegate = self
        
 //if a hotkey capture is in progress
 //(HotkeyRecorder.shared) when the user clicks away from this window, the
 //global Primary/Secondary shortcuts would otherwise stay disabled indefinitely
 //- HotkeyManager.unregisterShortcuts has no built-in timeout. Auto-cancel on
 //losing key status closes that gap without needing the user to remember to
 //press Escape first.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        
 //Mirrors the resign-key hook above: if the user tabs away to Finder,
 //drops a manually-downloaded model into ~/.config/whisper-models, and tabs
 //back to this still-open window, the Model & Language dropdown should stop
 //showing it as "(Not Downloaded)" without needing a full reopen.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
    }
    
    @objc public func windowDidResignKey(_ notification: Notification) {
        HotkeyRecorder.shared.cancelRecording()
    }
    
    @objc public func windowDidBecomeKey(_ notification: Notification) {
        appState.refreshModelAvailability()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
 ///Display the Preferences window, bringing Echo to the front if needed.
    public func showPreferences() {
        guard let window = self.window else { return }
        
 //Refresh audio devices and model-file availability whenever preferences
 //window is opened
        appState.refreshAudioDevices()
        appState.refreshModelAvailability()
        
        window.setContentSize(NSSize(width: 635, height: 485))
        
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    
 //MARK: - NSWindowDelegate
    public func windowWillClose(_ notification: Notification) {
 //Same safety net as windowDidResignKey, for the close-without-resigning-first
 //path (e.g. Cmd+W while the recorder is active).
        HotkeyRecorder.shared.cancelRecording()
    }
}
