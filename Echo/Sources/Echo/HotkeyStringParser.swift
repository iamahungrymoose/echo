import Foundation

//MARK: - Hotkey Config Parsing
//
//AppConfig.primaryShortcut/secondaryShortcut are plain strings like "Command+Shift+D"
//so the config file (FR-33's "operable entirely from console") can actually set them —
//today they're allow-listed schema fields that get printed in --status but never
//applied. This file is the fix: a pure,
//dependency-free parser (no AppKit/KeyboardShortcuts import) that turns that string
//into a validated `HotkeySpec`, plus a fixed, allow-listed table mapping key names to
//`HotkeySpec`. Keeping this pure (no AppKit) means it can be unit-tested with plain
//`swift test` on any machine, no macOS permissions or GUI needed — see
//Tests/EchoTests/HotkeyStringParserTests.swift.
//
//HotkeyManager.swift has the thin adapter from HotkeySpec to the actual
//KeyboardShortcuts.Shortcut type, since that conversion does need the real dependency.

///One modifier key, spelled out however a human is likely to type it in a config file.
public enum HotkeyModifier: String, CaseIterable {
    case command
    case shift
    case option
    case control
    
 ///Accepts common spellings/abbreviations case-insensitively. Returns nil for
 ///anything not recognized — FR-34 says malformed config values get rejected, not
 ///guessed at.
    static func from(_ token: String) -> HotkeyModifier? {
        switch token.trimmingCharacters(in: .whitespaces).lowercased() {
        case "command", "cmd", "⌘":
            return .command
        case "shift", "⇧":
            return .shift
        case "option", "opt", "alt", "⌥":
            return .option
        case "control", "ctrl", "⌃":
            return .control
        default:
            return nil
        }
    }
}

///A parsed, validated hotkey: a set of modifiers plus a single named key. Purely a data
///value — turning this into an actual global hotkey registration is HotkeyManager's job.
public struct HotkeySpec: Equatable {
    public let modifiers: Set<HotkeyModifier>
 ///Normalized lowercase key name (e.g. "d", "space", "f5") — see
 ///`HotkeySpec.allowedKeyNames` for the full allow-listed set.
    public let key: String
    
 ///Every key name this parser will accept. Deliberately a fixed allow-list (FR-34)
 ///rather than accepting arbitrary strings — an unrecognized key name fails to parse
 ///instead of silently becoming some fallback. Covers what's actually plausible for a
 ///global dictation hotkey; extend this set (and HotkeyManager's matching adapter
 ///table) if a real need for e.g. numpad or media keys comes up.
    public static let allowedKeyNames: Set<String> = {
        var names = Set<String>()
        names.formUnion("abcdefghijklmnopqrstuvwxyz".map { String($0) })
        names.formUnion((0...9).map { String($0) })
        names.formUnion((1...12).map { "f\($0)" })
        names.formUnion(["space", "return", "enter", "tab", "escape", "delete",
                          "up", "down", "left", "right"])
        return names
    }()
    
 ///Plain Command combos macOS owns: Quit, Close, Hide, Minimize, App Switcher, Spotlight.
 ///A global hotkey on one of these steals it from every app (bug B5).
    public var isReserved: Bool {
        modifiers == [.command] && ["q", "w", "h", "m", "tab", "space"].contains(key)
    }

 ///Parses strings like "Command+Shift+D" or "cmd+shift+g" — case-insensitive,
 ///tolerant of "cmd"/"ctrl"/"opt" abbreviations, requires at least one modifier (a
 ///global hotkey with zero modifiers would collide with normal typing) and exactly
 ///one trailing key token from the allow-list above. Returns nil on anything that
 ///doesn't fit that shape rather than guessing - the caller (AppConfig /
 ///HotkeyManager) is expected to log a warning and fall back to a safe default.
    public static func parse(_ raw: String) -> HotkeySpec? {
        let tokens = raw.split(separator: "+").map { String($0) }
        guard tokens.count >= 2 else { return nil }
        
        let keyToken = tokens.last!.trimmingCharacters(in: .whitespaces).lowercased()
        let modifierTokens = tokens.dropLast()
        
        guard allowedKeyNames.contains(keyToken) else { return nil }
        
        var modifiers = Set<HotkeyModifier>()
        for token in modifierTokens {
            guard let mod = HotkeyModifier.from(token) else { return nil }
            modifiers.insert(mod)
        }
        guard !modifiers.isEmpty else { return nil }
        
        return HotkeySpec(modifiers: modifiers, key: keyToken)
    }
}
