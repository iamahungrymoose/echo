import Foundation
import AppKit
import KeyboardShortcuts

//MARK: - Shortcut Name Extensions
extension KeyboardShortcuts.Name {
    public static let primaryDictation = Self("primaryDictation", default: .init(.d, modifiers: [.command, .shift]))
    public static let secondaryDictation = Self("secondaryDictation", default: .init(.g, modifiers: [.command, .shift]))
}

//MARK: - Global Hotkey Manager
///Manages registration and handling of global keyboard shortcuts via KeyboardShortcuts.
public final class HotkeyManager {
    public static let shared = HotkeyManager()
    
    private init() {}
    
 ///AppConfig.primaryShortcut/secondaryShortcut used
 ///to be printed in --status but never actually applied - config.json claimed to
 ///control the hotkeys but didn't. This makes it real: parses each string via the
 ///pure HotkeyStringParser (HotkeyStringParser.swift) and, if valid, explicitly
 ///overwrites KeyboardShortcuts' own persisted binding to match. Config is the source
 ///of truth on every launch (matches author "console/config-driven" philosophy, FR-33)
 ///- if 's future Preferences Recorder UI lets someone rebind a hotkey
 ///visually, its change handler should write the new value back into AppConfig and
 ///save it, not just let KeyboardShortcuts' own UserDefaults storage silently diverge
 ///from what's in config.json. An unparseable string logs a warning and leaves
 ///whatever binding is already in effect (the compiled-in default, or a previous
 ///valid config/user choice) - never crashes or silently does something unexpected.
    private var lastAppliedPrimary: String?
    private var lastAppliedSecondary: String?

    public func applyConfiguredShortcuts(_ config: AppConfig) {
        if lastAppliedPrimary != config.primaryShortcut {
            applyOne(config.primaryShortcut, to: .primaryDictation, label: "primaryShortcut")
            lastAppliedPrimary = config.primaryShortcut
        }
        if lastAppliedSecondary != config.secondaryShortcut {
            applyOne(config.secondaryShortcut, to: .secondaryDictation, label: "secondaryShortcut")
            lastAppliedSecondary = config.secondaryShortcut
        }
    }
    
    private func applyOne(_ raw: String, to name: KeyboardShortcuts.Name, label: String) {
        if !AppConfig.isShortcutBound(raw) {
            KeyboardShortcuts.setShortcut(nil, for: name)
            KeyboardShortcuts.disable(name)
            AppLogger.shared.info("Unbound / disabled \(label)", subsystem: "HotkeyManager")
            return
        }
        guard let spec = HotkeySpec.parse(raw) else {
            AppLogger.shared.warn("Ignoring malformed \(label) \"\(raw)\" in config, keeping existing binding.", subsystem: "HotkeyManager")
            return
        }
        guard let key = HotkeyManager.keyboardShortcutsKey(for: spec.key) else {
            AppLogger.shared.warn("Unrecognized key name in \(label) \"\(raw)\", keeping existing binding.", subsystem: "HotkeyManager")
            return
        }
        let modifiers = HotkeyManager.nsModifierFlags(for: spec.modifiers)
        KeyboardShortcuts.setShortcut(.init(key, modifiers: modifiers), for: name)
        KeyboardShortcuts.enable(name)
        AppLogger.shared.info("Applied \(label) from config: \(raw)", subsystem: "HotkeyManager")
    }
    
 ///Maps HotkeySpec's allow-listed key-name strings to KeyboardShortcuts.Key. NOTE:
 ///not build-verified against the real KeyboardShortcuts 1.15.0 API from this
 ///session (no Swift toolchain reachable) - the letter/digit/function-key cases
 ///should be right (they're the library's documented naming convention), but
 ///double-check the named cases (.escape/.delete/.upArrow etc.) compile as written
 ///during the next real `swift build` and adjust names if the library differs.
    private static func keyboardShortcutsKey(for name: String) -> KeyboardShortcuts.Key? {
        switch name {
        case "a": return .a
        case "b": return .b
        case "c": return .c
        case "d": return .d
        case "e": return .e
        case "f": return .f
        case "g": return .g
        case "h": return .h
        case "i": return .i
        case "j": return .j
        case "k": return .k
        case "l": return .l
        case "m": return .m
        case "n": return .n
        case "o": return .o
        case "p": return .p
        case "q": return .q
        case "r": return .r
        case "s": return .s
        case "t": return .t
        case "u": return .u
        case "v": return .v
        case "w": return .w
        case "x": return .x
        case "y": return .y
        case "z": return .z
        case "0": return .zero
        case "1": return .one
        case "2": return .two
        case "3": return .three
        case "4": return .four
        case "5": return .five
        case "6": return .six
        case "7": return .seven
        case "8": return .eight
        case "9": return .nine
        case "f1": return .f1
        case "f2": return .f2
        case "f3": return .f3
        case "f4": return .f4
        case "f5": return .f5
        case "f6": return .f6
        case "f7": return .f7
        case "f8": return .f8
        case "f9": return .f9
        case "f10": return .f10
        case "f11": return .f11
        case "f12": return .f12
        case "space": return .space
        case "return", "enter": return .return
        case "tab": return .tab
        case "escape": return .escape
        case "delete": return .delete
        case "up": return .upArrow
        case "down": return .downArrow
        case "left": return .leftArrow
        case "right": return .rightArrow
        default: return nil
        }
    }
    
    private static func nsModifierFlags(for modifiers: Set<HotkeyModifier>) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }
    
 ///Registers both Primary (Cmd+Shift+D) and Secondary (Cmd+Shift+G) shortcuts.
    public func registerShortcuts(
        onPrimary: @escaping () -> Void,
        onSecondary: @escaping () -> Void
    ) {
        AppLogger.shared.info("Registering global hotkeys: Primary (Cmd+Shift+D), Secondary (Cmd+Shift+G)", subsystem: "HotkeyManager")
        
        KeyboardShortcuts.onKeyUp(for: .primaryDictation) {
            AppLogger.shared.debug("Primary hotkey (Cmd+Shift+D) triggered.", subsystem: "HotkeyManager")
            onPrimary()
        }
        
        KeyboardShortcuts.onKeyUp(for: .secondaryDictation) {
            AppLogger.shared.debug("Secondary hotkey (Cmd+Shift+G) triggered.", subsystem: "HotkeyManager")
            onSecondary()
        }
    }
    
 ///Disables listeners
 ///
 ///also clears lastAppliedPrimary/lastAppliedSecondary.
 ///Without this, applyConfiguredShortcuts' change-detection (added same fix run)
 ///thinks nothing changed on the next call with the SAME config strings - which is
 ///exactly what happens on HotkeyRecorder.cancelRecording (Esc, or Preferences
 ///losing focus/closing mid-capture) and on re-recording the identical combo. Both
 ///go through this unregister -> re-apply-same-strings path, so without resetting
 ///the cache here, disable above is never undone and the app's global dictation
 ///hotkeys stay dead until an unrelated shortcut actually changes or the app
 ///restarts.
    public func unregisterShortcuts() {
        KeyboardShortcuts.disable(.primaryDictation)
        KeyboardShortcuts.disable(.secondaryDictation)
        lastAppliedPrimary = nil
        lastAppliedSecondary = nil
        AppLogger.shared.info("Unregistered global hotkeys.", subsystem: "HotkeyManager")
    }
}
