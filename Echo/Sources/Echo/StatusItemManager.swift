import AppKit
import SwiftUI
import Combine

///Manages the macOS Menu Bar status item and attached state popover.
///Dynamically updates the menu bar label with live elapsed/remaining timer.
@MainActor
public final class StatusItemManager: NSObject {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let appState: AppState
    private var cancellables = Set<AnyCancellable>()
    
    private var onOpenPreferences: () -> Void
    private var onQuit: () -> Void
    private var lastStatusTitle: String? = nil
    
    public init(
        appState: AppState,
        onOpenPreferences: @escaping () -> Void = {},
        onQuit: @escaping () -> Void = {}
    ) {
        self.appState = appState
        self.onOpenPreferences = onOpenPreferences
        self.onQuit = onQuit
        super.init()
        
        setupStatusItem()
        setupPopover()
        observeAppState()
    }
    
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            updateButtonAppearance(state: .idle, elapsed: 0, cutoff: appState.safetyCutoffSeconds)
        }
        self.statusItem = item
    }
    
    private func setupPopover() {
        let pop = NSPopover()
        pop.delegate = self
        pop.behavior = appState.config.keepMenuOpen ? .applicationDefined : .transient
        pop.animates = true
 //Fix: NSPopover draws its own chrome - the rounded box AND
 //the arrow - using a translucent vibrant material by default, entirely separate
 //from whatever background MenuBarView's SwiftUI content sets. 09f7a76 removed
 //the VisualEffectBlur(.popover) that used to sit behind the content (it was
 //fixing a real, different bug - an inner clipShape clipping the header buttons -
 //but didn't replace what made the popover's own chrome opaque). Forcing.darkAqua
 //here tells AppKit to render the popover's box and arrow as solid/opaque instead
 //of vibrant, which is what actually controls the arrow's appearance - the
 //content view's own background color never did.
        pop.appearance = NSAppearance(named: .darkAqua)
 //removed the hardcoded contentSize this commit
 //added. MenuBarView already fixes its own width via.frame(width: 300), so the
 //width component here was redundant, and the hardcoded height (280) is
 //shorter than the view's actual minimum intrinsic height - header (~42) +
 //divider (~1) + the state ZStack's own minHeight: 195 plus its 32pt of
 //vertical padding (~227) + divider (~1) + footer (~29) comes to roughly 300pt,
 //about 20pt taller than the popover was being forced to. That would clip the
 //bottom of the content (the footer's "On-device only" row) rather than fix
 //anything - the actual reported horizontal-shift bug was the status item
 //BUTTON's width changing (fixed below via monospacedDigitSystemFont), not the
 //popover's own content size. Leaving contentSize unset restores the normal
 //NSHostingController-driven auto-sizing that was already correct before this
 //commit.
        
        let contentView = MenuBarView(
            appState: appState,
            onOpenPreferences: { [weak self] in
                if !(self?.appState.config.keepMenuOpen ?? false) {
                    self?.popover?.performClose(nil)
                }
                self?.onOpenPreferences()
            },
            onQuit: { [weak self] in
                self?.onQuit()
            }
        )
        let hosting = NSHostingController(rootView: contentView)
 //Fix: NSPopover positions itself using its content view
 //controller's `preferredContentSize`, but NSHostingController does NOT keep
 //that in sync with its SwiftUI content's actual size by default - it has to be
 //opted into via `sizingOptions`. Without it, `preferredContentSize` stays at
 //whatever it happened to be set to (or a stale/default value), so NSPopover
 //anchors and sizes itself from the wrong number - independent of screen, notch,
 //or anything positional, which is exactly the symptom author measured: an
 //identical ~38-39pt gap between the button and the popover on BOTH the built-in
 //notched display and the notch-free external monitor. `.preferredContentSize`
 //tells the hosting controller to keep that property updated from the real
 //SwiftUI layout, which is what NSPopover needs to anchor accurately.
        hosting.sizingOptions = [.preferredContentSize]
        pop.contentViewController = hosting
        self.popover = pop
    }
    
    private func observeAppState() {
 //Observe state changes and elapsed time to update status bar title
        Publishers.CombineLatest3(
            appState.$currentState,
            appState.$elapsedSeconds,
            appState.$safetyCutoffSeconds
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] state, elapsed, cutoff in
            self?.updateButtonAppearance(state: state, elapsed: elapsed, cutoff: cutoff)
        }
        .store(in: &cancellables)
        
 //Dynamically toggle between.applicationDefined (pinned open) and.transient (auto-hide)
 //dropFirst ensures the initial value at launch doesn't fire prematurely during init;
 //launch presentation is handled safely by applicationDidFinishLaunching after menu bar layout.
        appState.$config
            .map(\.keepMenuOpen)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] keepOpen in
                guard let self = self else { return }
 //Design decision (2026-09-10, author +): toggling "Keep Menu Bar
 //Pinned" on never force-opens the popover - it only changes what
 //happens the NEXT time the user opens it by clicking the status item.
 //This is deliberate, not a missing feature: every attempt at showing
 //the popover programmatically (at launch, or here on toggle) ran into
 //the same underlying issue - NSStatusItem's window has no valid frame/
 //screen assignment until the Window Server round-trips, and AppKit
 //gives no callback for when that's done (see togglePopover(_:) below
 //for the full writeup). A user-initiated click can only ever happen
 //after that round-trip has already completed, so it's the only trigger
 //that's reliable by construction - no polling, no retries, no races.
                self.popover?.behavior = keepOpen ? .applicationDefined : .transient
                if !keepOpen, self.popover?.isShown == true {
                    self.popover?.performClose(nil)
                }
                self.updateButtonAppearance(state: self.appState.currentState, elapsed: self.appState.elapsedSeconds, cutoff: self.appState.safetyCutoffSeconds)
            }
            .store(in: &cancellables)
    }
    
    private func updateButtonAppearance(state: DictationState, elapsed: TimeInterval, cutoff: TimeInterval) {
        guard let button = statusItem?.button else { return }
        
        let isPopoverActive = popover?.isShown ?? false
        
        if isPopoverActive {
 //When the popover is actively shown on screen, keep the menu bar item at a rock-solid
 //standard square size with an icon only. Dynamically expanding to "🔴 MM:SS / MM:SS"
 //and collapsing on stop shifts the right-aligned menu bar item's origin and center,
 //which drags the attached NSPopover horizontally across the screen.
            statusItem?.length = NSStatusItem.squareLength
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            lastStatusTitle = nil
            
            switch state {
            case .recording:
                let img = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Echo Recording")
                img?.isTemplate = true
                button.image = img
            case .streaming:
                let img = NSImage(systemSymbolName: "waveform.badge.mic", accessibilityDescription: "Echo Streaming")
                img?.isTemplate = true
                button.image = img
            case .starting:
                let img = NSImage(systemSymbolName: "waveform.badge.plus", accessibilityDescription: "Echo Starting") ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Echo Starting")
                img?.isTemplate = true
                button.image = img
            case .finalizing:
                let img = NSImage(systemSymbolName: "waveform.badge.checkmark", accessibilityDescription: "Echo Finalizing") ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Echo Finalizing")
                img?.isTemplate = true
                button.image = img
            case .transcribing:
                let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Echo Transcribing")
                img?.isTemplate = true
                button.image = img
            case .idle:
                let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Echo")
                img?.isTemplate = true
                button.image = img
            case .error:
                let img = NSImage(systemSymbolName: "waveform.badge.exclamationmark", accessibilityDescription: "Echo Error") ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Echo Error")
                img?.isTemplate = true
                button.image = img
            }
            return
        }
        
 //Popover is closed (background dictation mode): show variable length status with live timer
        switch state {
        case .recording:
            statusItem?.length = NSStatusItem.variableLength
            button.image = nil
            let elapsedStr = formatTime(elapsed)
            let cutoffStr = formatTime(cutoff)
            let titleString = "🔴 \(elapsedStr) / \(cutoffStr)"
            
 //Only recompute and update attributedTitle when the formatted text actually changes
 //(prevents 10Hz subpixel invalidations and layout jitter from elapsed timer ticks)
            if lastStatusTitle != titleString {
                lastStatusTitle = titleString
                let baseFont = button.font ?? NSFont.menuBarFont(ofSize: 0)
                let font = NSFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .regular)
                button.attributedTitle = NSAttributedString(
                    string: titleString,
                    attributes: [
                        .font: font,
                        .foregroundColor: NSColor.labelColor
                    ]
                )
            }

        case .streaming:
            statusItem?.length = NSStatusItem.variableLength
            button.image = nil
            let elapsedStr = formatTime(elapsed)
            let titleString = "🔴 LIVE \(elapsedStr)"
            
            if lastStatusTitle != titleString {
                lastStatusTitle = titleString
                let baseFont = button.font ?? NSFont.menuBarFont(ofSize: 0)
                let font = NSFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .regular)
                button.attributedTitle = NSAttributedString(
                    string: titleString,
                    attributes: [
                        .font: font,
                        .foregroundColor: NSColor.labelColor
                    ]
                )
            }

        case .starting:
            statusItem?.length = NSStatusItem.variableLength
            lastStatusTitle = nil
            button.image = nil
            button.attributedTitle = NSAttributedString(string: "")
            button.title = "🔵 Starting…"

        case .finalizing:
            statusItem?.length = NSStatusItem.variableLength
            lastStatusTitle = nil
            button.image = nil
            button.attributedTitle = NSAttributedString(string: "")
            button.title = "🟡 Saving…"
            
        case .transcribing:
            statusItem?.length = NSStatusItem.variableLength
            lastStatusTitle = nil
            button.image = nil
            button.attributedTitle = NSAttributedString(string: "")
            button.title = "🟡 Transcribing…"
            
        case .idle, .error:
            lastStatusTitle = nil
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            statusItem?.length = NSStatusItem.squareLength
            if let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Echo") {
                img.isTemplate = true
                button.image = img
            }
        }
    }
    
    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        
        if event.type == .rightMouseUp {
 //Right-click: present quick action menu
            showContextMenu()
        } else {
 //Left-click: toggle popover
            togglePopover(sender)
        }
    }
    
 ///Shows/hides the popover in response to a status item click. This is deliberately
 ///the ONLY place Echo ever calls `popover.show(...)` - see the design-decision log
 ///in design history for the full history, but the short version: six
 ///commits across one session tried to make the popover auto-show reliably at
 ///launch (a hardcoded delay, a frame-origin poll, `applicationDidFinishLaunching`,
 ///a Combine-trigger race fix, a frame+height retry poll, then a frame+screen retry
 ///poll) because `NSStatusItem`'s button window has no valid frame or screen
 ///assignment until the out-of-process Window Server finishes placing it, and AppKit
 ///has no public callback for when that happens - not even `applicationDidFinishLaunching`.
 ///Every fix was chasing that same gap with a better heuristic.
 ///
 ///The actual fix was to stop trying to show the popover programmatically at all.
 ///A user's click can only happen after the status item already has a real,
 ///on-screen position - so anchoring to a click is correct by construction, on any
 ///display configuration, with no timing code whatsoever. Echo now opens its popover
 ///only here, and "Keep Menu Bar Pinned" (`keepMenuOpen`) only takes effect the next
 ///time the user opens it this way - toggling the preference, or launching the app,
 ///never forces it open.
    public func togglePopover(_ sender: Any?) {
        guard let popover = popover, let button = statusItem?.button else { return }
        
        if popover.isShown {
            popover.close()
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        updateButtonAppearance(state: appState.currentState, elapsed: appState.elapsedSeconds, cutoff: appState.safetyCutoffSeconds)
    }
    
 ///Programmatically reveals the popover if not already open.
 ///Used when the user completes the first-run onboarding wizard so they immediately
 ///see where Echo lives in the macOS menu bar and how to interact with it.
    public func showPopover() {
        guard let popover = popover, let button = statusItem?.button else { return }
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            updateButtonAppearance(state: appState.currentState, elapsed: appState.elapsedSeconds, cutoff: appState.safetyCutoffSeconds)
        }
    }
    
 ///Regression guard for the 2026-09-10 anchor-gap bug (see STYLEGUIDE.md's "Prefer
 ///the Simplest Correct Fix" and the matching design history entries): `NSPopover`
 ///anchors and sizes itself from its content view controller's
 ///`preferredContentSize`, and `NSHostingController` only keeps that synced with the
 ///real SwiftUI content when `sizingOptions` opts into it. Without this, the popover
 ///silently drifts away from the status item button - by a fixed, screen-independent
 ///amount, so it's easy to mistake for a display/notch/multi-monitor issue instead of
 ///what it actually is. `EchoTests` asserts this stays `true`; if a future edit to
 ///`setupPopover` ever drops `sizingOptions`, that test catches it in under a
 ///second, well before anyone has to reach for `NSScreen.safeAreaInsets` again.
    public var popoverTracksContentSize: Bool {
        (popover?.contentViewController as? NSHostingController<MenuBarView>)?
            .sizingOptions.contains(.preferredContentSize) ?? false
    }
    
    private func showContextMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu()
        
        menu.addItem(NSMenuItem(title: "Project Echo", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        
        switch appState.currentState {
        case .idle, .error:
            let actions: [(HotkeyAction, Selector)] = [
                (appState.config.primaryAction, #selector(menuPrimaryAction)),
                (appState.config.secondaryAction, #selector(menuSecondaryAction))
            ]
            for (action, selector) in actions {
                let item = NSMenuItem(title: action.menuTitle, action: selector, keyEquivalent: "")
                let img = NSImage(systemSymbolName: action.systemImageName, accessibilityDescription: nil)
                img?.isTemplate = true
                item.image = img
                menu.addItem(item)
            }

        case .recording:
            menu.addItem(NSMenuItem(title: "Stop Recording", action: #selector(menuPrimaryAction), keyEquivalent: ""))

        case .streaming:
            menu.addItem(NSMenuItem(title: "Stop Meeting Mode", action: #selector(menuPrimaryAction), keyEquivalent: ""))

        case .starting:
            menu.addItem(NSMenuItem(title: "Cancel Starting", action: #selector(menuPrimaryAction), keyEquivalent: ""))

        case .finalizing, .transcribing:
            let finishingItem = NSMenuItem(title: "Finishing session…", action: nil, keyEquivalent: "")
            finishingItem.isEnabled = false
            menu.addItem(finishingItem)
        }
        
        let diarizeTitle = appState.isDiarizationActive ? "Disable Speaker Diarization" : "Enable Speaker Diarization"
        let diarizeItem = NSMenuItem(title: diarizeTitle, action: #selector(menuToggleDiarization), keyEquivalent: "")
        let diarizeImg = NSImage(systemSymbolName: appState.isDiarizationActive ? "person.3.fill" : "person.fill", accessibilityDescription: nil)
        diarizeImg?.isTemplate = true
        diarizeItem.image = diarizeImg
        menu.addItem(diarizeItem)
        
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Preferences…", action: #selector(menuPreferences), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Open Transcript Log", action: #selector(menuTranscriptLog), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Activity Log", action: #selector(menuActivityLog), keyEquivalent: ""))
        
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Echo", action: #selector(menuQuit), keyEquivalent: "q"))
        
        for item in menu.items {
            item.target = self
        }
        
        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil // Clear menu after display so left-click continues to trigger popover
    }
    
    @objc private func menuPrimaryAction() {
        HotkeyRouter.handle(isPrimary: true)
    }

    @objc private func menuSecondaryAction() {
        HotkeyRouter.handle(isPrimary: false)
    }
    
    @objc private func menuToggleDiarization() {
        appState.toggleDiarizationActive()
    }
    
    @objc private func menuPreferences() {
        onOpenPreferences()
    }
    
    @objc private func menuTranscriptLog() {
        appState.openTranscriptLog()
    }
    
    @objc private func menuActivityLog() {
        appState.openActivityLog()
    }
    
    @objc private func menuQuit() {
        onQuit()
    }
    
    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

//MARK: - NSPopoverDelegate
extension StatusItemManager: NSPopoverDelegate {
    public func popoverShouldClose(_ popover: NSPopover) -> Bool {
        return true
    }
    
    public func popoverDidClose(_ notification: Notification) {
        updateButtonAppearance(state: appState.currentState, elapsed: appState.elapsedSeconds, cutoff: appState.safetyCutoffSeconds)
    }
    
    public func popoverWillShow(_ notification: Notification) {
        updateButtonAppearance(state: appState.currentState, elapsed: appState.elapsedSeconds, cutoff: appState.safetyCutoffSeconds)
    }
}
