import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import Carbon

//MARK: - Native Text Insertion
///Inserts transcribed text directly at the active blinking cursor using NSPasteboard and CGEvent.
///Eliminates all dependencies on pbcopy, osascript, or AppleScript.
public final class TextInsertion {
    public static let shared = TextInsertion()
    
    private init() {}
    
 ///Checks whether the application has Accessibility permissions to post CGEvents.
 ///If prompt is true, macOS prompts the user to grant permission in System Settings.
    public static func checkAccessibilityPermission(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let isTrusted = AXIsProcessTrustedWithOptions(options)
        if !isTrusted {
            if prompt {
                AppLogger.shared.warn("Accessibility permission NOT granted. Cursor insertion will fail unless granted in System Settings -> Privacy & Security -> Accessibility.", subsystem: "TextInsertion")
            } else {
                AppLogger.shared.debug("Accessibility permission check: not granted.", subsystem: "TextInsertion")
            }
        } else {
            AppLogger.shared.debug("Accessibility permission verified.", subsystem: "TextInsertion")
        }
        return isTrusted
    }
    
 ///Opens macOS System Settings directly to Privacy & Security -> Accessibility.
    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    
 ///Copies text to NSPasteboard and simulates Cmd+V via CGEvent.
    @discardableResult
    public func pasteAtCursor(_ text: String) -> Bool {
        guard !text.isEmpty else {
            AppLogger.shared.warn("Skipping paste: text is empty.", subsystem: "TextInsertion")
            return false
        }
        
 //1. Native check: if macOS Secure Event Input is enabled (e.g. password fields,
 //terminal secure keyboard entry, password managers), synthetic CGEvent keystrokes
 //are blocked by the OS. Skip synthetic paste immediately before checking Accessibility
 //to avoid popping spurious permission prompts when typing into secure inputs.
        if IsSecureEventInputEnabled() {
            AppLogger.shared.warn("Secure event input is active; skipping synthetic paste and using clipboard fallback.", subsystem: "TextInsertion")
            return false
        }

 //2. Accessibility verification (prompt: false to avoid modal OS alerts during active dictation)
        let isTrusted = TextInsertion.checkAccessibilityPermission(prompt: false)
 //Architecture trade-off note:
 //Previously bailed out here without touching NSPasteboard to avoid clobbering
 //clipboard data when Accessibility was missing. However, for a dictation app,
 //silently dropping user speech is worse than overwriting the clipboard.
 //On false return, OutputManager now executes copyToClipboard as an intentional
 //fallback, notifies the user via HUD toast, and records to transcripts.log.
        guard isTrusted else {
            AppLogger.shared.warn("Cannot paste text at cursor: Accessibility permission missing; falling back to clipboard.", subsystem: "TextInsertion")
            return false
        }
        
 //1. Copy text to NSPasteboard
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let success = pasteboard.setString(text, forType: .string)
        guard success else {
            AppLogger.shared.error("Failed to copy text to NSPasteboard.", subsystem: "TextInsertion")
            return false
        }
        
 //2. Synthesize Cmd+V via CGEvent
 //Virtual key code 0x09 is 'v' on standard ANSI keyboards (kVK_ANSI_V)
        let vKeyCode: CGKeyCode = 0x09
        
        guard let keyDownEvent = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: true),
              let keyUpEvent = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: false) else {
            AppLogger.shared.error("Failed to construct CGEvent for Cmd+V paste.", subsystem: "TextInsertion")
            return false
        }
        
        keyDownEvent.flags = .maskCommand
        keyUpEvent.flags = .maskCommand
        
 //Brief pause to allow window manager focus stabilization
        usleep(25_000) // 25ms
        
        keyDownEvent.post(tap: .cghidEventTap)
        usleep(15_000) // 15ms
        keyUpEvent.post(tap: .cghidEventTap)
        
        AppLogger.shared.info("Successfully posted Cmd+V CGEvent to paste text at cursor (\(text.count) characters).", subsystem: "TextInsertion")
        return true
    }
    
 ///Copies text to NSPasteboard directly without synthesizing a Cmd+V keystroke.
 ///Used when stopping from UI buttons where mouse click focus is on the app rather than target editor.
    @discardableResult
    public func copyToClipboard(_ text: String) -> Bool {
        guard !text.isEmpty else {
            AppLogger.shared.warn("Skipping copy: text is empty.", subsystem: "TextInsertion")
            return false
        }
        
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let success = pasteboard.setString(text, forType: .string)
        if success {
            AppLogger.shared.info("Successfully copied text to clipboard buffer (\(text.count) characters).", subsystem: "TextInsertion")
        } else {
            AppLogger.shared.error("Failed to copy text to NSPasteboard.", subsystem: "TextInsertion")
        }
        return success
    }
}
