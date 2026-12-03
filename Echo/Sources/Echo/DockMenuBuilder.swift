import AppKit

///Builds contextual right-click menu items for the macOS Dock icon.
@MainActor
public enum DockMenuBuilder {
    public static func buildDockMenu(
        state: DictationState,
        target: AnyObject?,
        toggleRecordingAction: Selector?,
        toggleMeetingModeAction: Selector?,
        preferencesAction: Selector?
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

 //each state below previously built its two
 //NSMenuItems by hand (title/action/keyEquivalent, then target, then isEnabled,
 //then addItem) - eight nearly-identical blocks for what is really one recipe:
 //"make a menu item, enable it or not". `item(...)` below is that recipe.
        func item(_ title: String, action: Selector?, enabled: Bool) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.target = enabled ? target : nil
            menuItem.isEnabled = enabled
            return menuItem
        }

        switch state {
        case .recording:
            menu.addItem(item("Stop Recording", action: toggleRecordingAction, enabled: true))
            menu.addItem(item("Meeting Mode", action: nil, enabled: false))

        case .streaming:
            menu.addItem(item("Start Recording", action: nil, enabled: false))
            menu.addItem(item("Stop Meeting Mode", action: toggleMeetingModeAction, enabled: true))

        case .starting:
            menu.addItem(item("Starting Live Stream…", action: nil, enabled: false))
            menu.addItem(item("Cancel Starting", action: toggleMeetingModeAction, enabled: true))

        case .finalizing:
            menu.addItem(item("Finalizing Session…", action: nil, enabled: false))
            menu.addItem(item("Meeting Mode", action: nil, enabled: false))

        case .transcribing:
            menu.addItem(item("Transcribing…", action: nil, enabled: false))
            menu.addItem(item("Meeting Mode", action: nil, enabled: false))

        case .idle, .error:
            menu.addItem(item("Start Recording", action: toggleRecordingAction, enabled: true))
            menu.addItem(item("Meeting Mode", action: toggleMeetingModeAction, enabled: true))
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(item("Preferences…", action: preferencesAction, enabled: true))

        return menu
    }
}
