import AppKit

//MARK: - Interactive Hotkey Recorder
//
//Preferences previously only showed the current Primary/Secondary hotkey as a
//read-only badge - there was no way to actually rebind from the UI, despite the
//config-side plumbing (HotkeyStringParser, HotkeyManager.applyConfiguredShortcuts)
//already existing and being verified since the CR. This closes that gap.
//
//Interaction, per author: click a button, then press the new key combo.
//"Hijack all hotkeys" while recording means two distinct things, each needing its own
//mechanism:
//1. While the app has focus (the normal case - Preferences is the frontmost window),
//an NSEvent LOCAL monitor on.keyDown sees the keystroke before AppKit's normal
//responder chain (menu key-equivalents, text fields, etc.) gets a chance at it.
//Returning nil from the monitor swallows the event so nothing else reacts to it.
//2. The two shortcuts being edited are THEMSELVES system-wide global hotkeys (via
//KeyboardShortcuts/Carbon), registered independently of window focus. If the user
//is recording a new Primary combo and happens to type the CURRENT Primary or
//Secondary combo, that global registration would also fire (toggling real
//dictation) at the same instant the local monitor captures it for the recorder.
//HotkeyManager.shared.unregisterShortcuts is called for the duration of any
//capture to prevent that collision, and re-applied afterward (success, cancel, or
//the Preferences window losing focus/closing - see PreferencesWindowController)
//via HotkeyManager.shared.applyConfiguredShortcuts(config).
public enum HotkeyTarget: String {
    case primary
    case secondary
}

@MainActor
public final class HotkeyRecorder: ObservableObject {
    public static let shared = HotkeyRecorder()

    @Published public private(set) var activeTarget: HotkeyTarget?
    @Published public private(set) var errorMessage: String?

    private var monitor: Any?

    private init() {}

    public func beginRecording(_ target: HotkeyTarget) {
 //Only one capture at a time; starting a new one cancels any other in progress
 //(and restores its shortcuts first via endRecording's re-registration below).
        stopMonitoring()

        activeTarget = target
        errorMessage = nil

 //Prevent the currently-registered global shortcuts from firing while we
 //capture the next combo (see file header) - the "hijack" behavior.
        HotkeyManager.shared.unregisterShortcuts()

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.handleKeyDown(event)
            return nil // swallow - the recorder is consuming this event, not the app
        }
    }

 ///Cancels an in-progress capture without changing the config, and restores
 ///whatever shortcuts were already saved. Safe to call when nothing is recording.
    public func cancelRecording() {
        guard activeTarget != nil else { return }
        errorMessage = nil
        stopMonitoring()
        HotkeyManager.shared.applyConfiguredShortcuts(AppState.shared.config)
    }

 ///Unbinds/disables the specified shortcut target.
    public func unbind(_ target: HotkeyTarget) {
        stopMonitoring()
        errorMessage = nil
        AppState.shared.updateConfig { cfg in
            switch target {
            case .primary: cfg.primaryShortcut = ""
            case .secondary: cfg.secondaryShortcut = ""
            }
        }
        AppLogger.shared.info("Unbound shortcut for \(target.rawValue)", subsystem: "HotkeyRecorder")
    }

 ///Unbinds/disables both primary and secondary hotkeys.
    public func unbindAll() {
        stopMonitoring()
        errorMessage = nil
        AppState.shared.updateConfig { cfg in
            cfg.primaryShortcut = ""
            cfg.secondaryShortcut = ""
        }
        AppLogger.shared.info("Unbound all hotkeys", subsystem: "HotkeyRecorder")
    }

    private func stopMonitoring() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            self.monitor = nil
        }
        activeTarget = nil
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard let target = activeTarget else { return }

        if event.keyCode == 53 { // Escape - standard "cancel" convention for key recorders
            cancelRecording()
            return
        }

        let relevantModifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if (event.keyCode == 51 || event.keyCode == 117) && relevantModifiers.isEmpty { // Unmodified Delete / Backspace - unbind shortcut
            unbind(target)
            return
        }

        guard let raw = HotkeyRecorder.configString(for: event) else {
            errorMessage = "Use at least one modifier key (⌘⇧⌥⌃) plus a letter, number, or function key."
            return
        }

        guard let spec = HotkeySpec.parse(raw) else {
            errorMessage = "That key combination isn't supported."
            return
        }
        if spec.isReserved {
            errorMessage = "macOS uses that for Quit, Close, Hide, Minimize, App Switcher or Spotlight. Choose another."
            return
        }

        let appState = AppState.shared
        let otherRaw = (target == .primary) ? appState.config.secondaryShortcut : appState.config.primaryShortcut
        if let otherSpec = HotkeySpec.parse(otherRaw), otherSpec == spec {
            errorMessage = "Already in use by the \(target == .primary ? "Secondary" : "Primary") hotkey."
            return
        }

        appState.updateConfig { cfg in
            switch target {
            case .primary: cfg.primaryShortcut = raw
            case .secondary: cfg.secondaryShortcut = raw
            }
        }
 //AppState.updateConfig re-applies HotkeyManager.applyConfiguredShortcuts on every
 //mutation (see AppState.swift), so the new binding goes live immediately - no
 //separate re-registration call needed here.

        errorMessage = nil
        stopMonitoring()
    }

 ///Builds a HotkeyStringParser-compatible "Command+Shift+D" string from a raw
 ///NSEvent.keyDown, using the exact modifier spellings + allow-listed key names
 ///HotkeySpec.parse expects. Returns nil if there's no modifier, or the key isn't in
 ///the allow-list (e.g. plain punctuation) - surfaced by the caller as a validation
 ///message rather than silently accepted.
    private static func configString(for event: NSEvent) -> String? {
        var modifierTokens: [String] = []
        let flags = event.modifierFlags
        if flags.contains(.command) { modifierTokens.append("Command") }
        if flags.contains(.shift) { modifierTokens.append("Shift") }
        if flags.contains(.option) { modifierTokens.append("Option") }
        if flags.contains(.control) { modifierTokens.append("Control") }
        guard !modifierTokens.isEmpty else { return nil }

        guard let keyName = keyName(for: event.keyCode) else { return nil }
        return (modifierTokens + [keyName]).joined(separator: "+")
    }

 ///Virtual keycode -> HotkeySpec.allowedKeyNames name. Layout-independent (uses the
 ///physical keyCode, not event.characters, so it behaves the same regardless of
 ///keyboard layout) - covers exactly the same key set HotkeySpec/HotkeyManager
 ///already support. NOTE: not build-verified against real hardware from this session
 ///(no Swift toolchain reachable) - these are the standard ANSI US keyboard virtual
 ///keycodes; double-check against a real keyDown log during the next build.
    private static func keyName(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 0: return "a"
        case 11: return "b"
        case 8: return "c"
        case 2: return "d"
        case 14: return "e"
        case 3: return "f"
        case 5: return "g"
        case 4: return "h"
        case 34: return "i"
        case 38: return "j"
        case 40: return "k"
        case 37: return "l"
        case 46: return "m"
        case 45: return "n"
        case 31: return "o"
        case 35: return "p"
        case 12: return "q"
        case 15: return "r"
        case 1: return "s"
        case 17: return "t"
        case 32: return "u"
        case 9: return "v"
        case 13: return "w"
        case 7: return "x"
        case 16: return "y"
        case 6: return "z"
        case 29: return "0"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        case 122: return "f1"
        case 120: return "f2"
        case 99: return "f3"
        case 118: return "f4"
        case 96: return "f5"
        case 97: return "f6"
        case 98: return "f7"
        case 100: return "f8"
        case 101: return "f9"
        case 109: return "f10"
        case 103: return "f11"
        case 111: return "f12"
        case 49: return "space"
        case 36: return "return"
        case 48: return "tab"
        case 51: return "delete"
        case 126: return "up"
        case 125: return "down"
        case 123: return "left"
        case 124: return "right"
        default: return nil
        }
    }
}
