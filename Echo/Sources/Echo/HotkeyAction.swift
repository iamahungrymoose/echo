import Foundation

//MARK: - Per-Hotkey Actions

///What a global hotkey does when pressed while Echo is idle. Each of the two hotkeys has one.
public enum HotkeyAction: String, Codable, CaseIterable, Sendable {
    case meetingMode   = "meeting-mode"
    case pasteAtCursor = "paste-at-cursor"
    case clipboardCopy = "clipboard-copy"
    case inboxNote     = "inbox-note"

    public var title: String {
        switch self {
        case .meetingMode:   return "Meeting Mode"
        case .pasteAtCursor: return "Dictate, paste at cursor"
        case .clipboardCopy: return "Dictate, copy to clipboard"
        case .inboxNote:     return "Dictate, save note to inbox"
        }
    }

    public var systemImageName: String {
        switch self {
        case .meetingMode:   return "person.2.wave.2"
        case .pasteAtCursor: return "cursorarrow.rays"
        case .clipboardCopy: return "doc.on.clipboard"
        case .inboxNote:     return "tray.and.arrow.down"
        }
    }

 ///Short label for badges, HUD action pills, and status indicators.
    public var shortTitle: String {
        switch self {
        case .meetingMode:   return "Meeting"
        case .pasteAtCursor: return "Paste"
        case .clipboardCopy: return "Clipboard"
        case .inboxNote:     return "Inbox Note"
        }
    }

 ///Action button label for compact buttons (e.g. MenuBarView idle buttons).
    public var buttonTitle: String {
        switch self {
        case .meetingMode:   return "Meeting Mode"
        case .pasteAtCursor: return "Paste at Cursor"
        case .clipboardCopy: return "Copy to Clipboard"
        case .inboxNote:     return "Save to Inbox"
        }
    }

 ///Action title formatted for menus (e.g. status item right-click context menu).
    public var menuTitle: String {
        self == .meetingMode ? "Start Meeting Mode" : "Start Dictation (\(buttonTitle))"
    }

 ///Where dictated text goes. Nil for Meeting Mode, which writes a live session instead.
    public var outputMode: OutputMode? {
        switch self {
        case .meetingMode:   return nil
        case .pasteAtCursor: return .cursorPaste
        case .clipboardCopy: return .clipboardCopy
        case .inboxNote:     return .inboxDump
        }
    }

    init(outputMode: OutputMode) {
        switch outputMode {
        case .cursorPaste:   self = .pasteAtCursor
        case .clipboardCopy: self = .clipboardCopy
        case .inboxDump:     self = .inboxNote
        }
    }
}

///What a hotkey press should do given the current state. Pure, so it is unit-tested
///without audio hardware (see HotkeyActionTests).
public enum HotkeyDecision: Equatable {
    case start(HotkeyAction)
    case stopDictation(OutputMode)
    case stopMeeting
 ///`notice` is shown in the HUD; nil means ignore silently (log only).
    case ignore(notice: String?)
}

public enum HotkeyRouter {
 ///author rule: a secondary press during a live meeting is ignored with a
 ///notice, so a stray key can't end a deposition. Before this, the secondary hotkey
 ///went through `toggle(mode:)`, which stopped a live meeting.
 ///The primary keeps its old behavior: it always stops whatever is running.
    public static func decide(action: HotkeyAction, isPrimary: Bool, state: DictationState) -> HotkeyDecision {
        switch state {
        case .idle, .error:
            return .start(action)
        case .recording(let mode, _):
            return .stopDictation(mode)
        case .streaming, .starting:
            return (isPrimary || action == .meetingMode)
                ? .stopMeeting
                : .ignore(notice: "Meeting in progress")
        case .finalizing, .transcribing:
            return .ignore(notice: isPrimary ? nil : "Still processing the last session")
        }
    }

 ///Runs the decision for one hotkey press.
    @MainActor
    public static func handle(isPrimary: Bool) {
        let sm = DictationStateMachine.shared
        let config = AppState.shared.config
        let action = isPrimary ? config.primaryAction : config.secondaryAction
        let decision = decide(action: action, isPrimary: isPrimary, state: sm.currentState)
        let label = isPrimary ? "Primary" : "Secondary"

        switch decision {
        case .start(let action):
            if let mode = action.outputMode {
                sm.toggle(mode: mode)
            } else {
                sm.startLiveStreaming()
            }
        case .stopDictation(let mode):
            sm.stopRecording(mode: mode)
        case .stopMeeting:
            _ = sm.stopLiveStreaming()
        case .ignore(let notice):
            AppLogger.shared.info("\(label) hotkey ignored in state \(sm.currentState.description).", subsystem: "Daemon")
            if let notice {
                AppState.shared.showHUDNotice(notice)
            }
        }
    }
}
