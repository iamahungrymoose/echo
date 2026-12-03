import Foundation
import AppKit
import AVFoundation
import CWhisper
import KeyboardShortcuts

//MARK: - Global Shutdown Coordinator
@MainActor
final class DaemonLifecycle: NSObject, NSApplicationDelegate {
    var statusItemManager: StatusItemManager?
    var hudController: FloatingHUDController?
    var preferencesController: PreferencesWindowController?
    var onboardingController: OnboardingWindowController?
    var appState: AppState?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLogger.shared.info("Project Echo daemon event loop started.", subsystem: "Daemon")
 //Design decision (2026-09-10, author +): Echo never auto-shows or auto-pins
 //its popover at launch. See StatusItemManager's doc comment on togglePopover(_:)
 //for the full rationale - this replaced six commits' worth of attempts to make
 //launch-time auto-show reliable across every monitor configuration.
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        AppLogger.shared.info("Daemon shutting down via applicationWillTerminate...", subsystem: "Daemon")
        executeCoreSubsystemShutdown()
    }
    
 ///Only reachable via a genuine Dock-icon click, which can only happen after
 ///launch has fully finished and the status item already has a real on-screen
 ///frame - so routing this through togglePopover(_:) doesn't reintroduce the
 ///launch-time auto-show race StatusItemManager's doc comment describes (that
 ///was about showing the popover with no user gesture at all, before the
 ///button had a valid position; this is anchored to one). Opens the menu bar
 ///popover, matching author ask: the Dock icon should be a second way into the
 ///same menu, not a separate window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            statusItemManager?.togglePopover(nil)
        }
        return true
    }
    
 ///Provides custom items in the macOS Dock icon's contextual right-click menu.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let state = appState ?? AppState.shared
        return DockMenuBuilder.buildDockMenu(
            state: state.currentState,
            target: self,
            toggleRecordingAction: #selector(dockToggleRecording),
            toggleMeetingModeAction: #selector(dockToggleMeetingMode),
            preferencesAction: #selector(dockOpenPreferences)
        )
    }
    
    @objc func dockToggleRecording() {
        let state = appState ?? AppState.shared
        state.toggleRecording()
    }
    
    @objc func dockToggleMeetingMode() {
        let state = appState ?? AppState.shared
        state.toggleLiveStreaming()
    }

    @objc func dockOpenPreferences() {
        preferencesController?.showPreferences()
    }
    
    @objc func menuQuit() {
        performGracefulShutdown("Quit Menu Action")
    }
}

var lifecycleDelegate: DaemonLifecycle?

//Held at file scope so ARC doesn't deallocate (and implicitly cancel) these the
//moment setupSignalHandling returns - DispatchSourceSignal has no other owner.
var sigintSource: DispatchSourceSignal?
var sigtermSource: DispatchSourceSignal?

///Performs core subsystem resource deallocation (model downloads, shortcuts, state machine, crash marker, single-instance lock).
///Single canonical sequence called by both interactive/signal shutdowns and OS-level applicationWillTerminate.
@MainActor
func executeCoreSubsystemShutdown() {
    ModelDownloader.shared.cancelDownload(synchronousWaitTimeout: 1.0)
    HotkeyManager.shared.unregisterShortcuts()
    DictationStateMachine.shared.shutdown()
    CrashDetector.shared.markCleanShutdown()
    SingleInstanceGuard.shared.releaseLock()
}

///Performs clean shutdown with transparent deloading overlay.
@MainActor
func performGracefulShutdown(_ label: String) {
    print("\n🛑 Caught \(label). Performing graceful shutdown...")
    AppLogger.shared.info("Shutdown initiated by \(label).", subsystem: "Daemon")
    
    let overlay = ActivityOverlayController.shared
    overlay.show(isShutdown: true, steps: [
        "Saving in-flight model downloads…",
        "Unregistering global shortcuts…",
        "Freeing Metal GPU context & audio buffers…",
        "Releasing single-instance process lock…"
    ])
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
    ModelDownloader.shared.cancelDownload(synchronousWaitTimeout: 1.0)
    overlay.completeStep(at: 0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
    HotkeyManager.shared.unregisterShortcuts()
    overlay.completeStep(at: 1)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
    DictationStateMachine.shared.shutdown()
    overlay.completeStep(at: 2)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
    CrashDetector.shared.markCleanShutdown()
    SingleInstanceGuard.shared.releaseLock()
    overlay.completeStep(at: 3)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    
    overlay.dismiss(animated: false)
    exit(0)
}

func setupSignalHandling() {
    signal(SIGINT, SIG_IGN)
    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    intSource.setEventHandler {
        DispatchQueue.main.async {
            performGracefulShutdown("SIGINT (Ctrl+C)")
        }
    }
    intSource.resume()
    sigintSource = intSource
    
    signal(SIGTERM, SIG_IGN)
    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termSource.setEventHandler {
        DispatchQueue.main.async {
            performGracefulShutdown("SIGTERM")
        }
    }
    termSource.resume()
    sigtermSource = termSource
}

//CLI diagnostic runners (runSingleShotTest, printStatus, runLoopbackTest) and EchoBench
//have been extracted to CLIRunners.swift and EchoBench.swift to keep main.swift clean.

//MARK: - Main Execution Runner
@MainActor
func main() {
    let args = CommandLine.arguments
    var config = AppConfig.load()
    
 //Parse arguments
    var isStatus = false
    var isTestPaste = false
    var isTestDump = false
    var isTestLoopback = false
    var isBench = false
    var benchRuns = 3
    var benchGpuOnly = false
    var benchFixture: String? = nil
    var benchChunked = false
    var benchChunkSize: Double = 2.0
    var singleShot = false
    var synthAudio = false
    var duration: Double = 5.0
    var customModel: String? = nil
    var diarizationBenchWav: String? = nil
    
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--daemon":
            break
        case "--status":
            isStatus = true
        case "--diarization-bench":
            if i + 1 < args.count {
                diarizationBenchWav = NSString(string: args[i + 1]).expandingTildeInPath
                i += 1
            }
        case "--bench":
            isBench = true
        case "--runs":
            if i + 1 < args.count, let r = Int(args[i + 1]) {
                benchRuns = r
                i += 1
            }
        case "--gpu-only":
            benchGpuOnly = true
        case "--fixture":
            if i + 1 < args.count {
                benchFixture = NSString(string: args[i + 1]).expandingTildeInPath
                i += 1
            }
        case "--chunked":
            benchChunked = true
        case "--chunk-size":
            if i + 1 < args.count, let cs = Double(args[i + 1]) {
                benchChunkSize = cs
                i += 1
            }
        case "--test-paste":
            isTestPaste = true
        case "--test-dump":
            isTestDump = true
        case "--test-loopback":
            isTestLoopback = true
            if i + 1 < args.count, let dur = Double(args[i + 1]) {
                duration = dur
                i += 1
            }
        case "--synth":
            singleShot = true
            synthAudio = true
        case "--duration":
            singleShot = true
            if i + 1 < args.count, let dur = Double(args[i + 1]) {
                duration = dur
                i += 1
            }
        case "--model":
            if i + 1 < args.count {
                customModel = NSString(string: args[i + 1]).expandingTildeInPath
                i += 1
            }
        case "--debug":
            config.debug = true
            AppLogger.shared.isDebugEnabled = true
        default:
            break
        }
        i += 1
    }
    
    if let custom = customModel {
        config.modelPath = custom
    }
    
    if config.debug {
        AppLogger.shared.isDebugEnabled = true
    }
    
    if isStatus {
        printStatus(config: config)
        return
    }

    if let wav = diarizationBenchWav {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            await runDiarizationBench(wavPath: wav)
            semaphore.signal()
        }
        while semaphore.wait(timeout: .now() + 0.1) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        exit(0)
    }

    if isBench {
        let fixtureURL: URL? = benchFixture != nil ? URL(fileURLWithPath: benchFixture!) : nil
        let benchOptions = EchoBenchOptions(
            modelPath: config.resolvedModelPath,
            useCoreML: !benchGpuOnly,
            runs: benchRuns,
            duration: duration,
            fixtureAudioURL: fixtureURL,
            chunked: benchChunked,
            chunkSizeSeconds: benchChunkSize
        )
        guard EchoBench.run(options: benchOptions) != nil else {
            exit(1)
        }
        return
    }
    
    if singleShot {
        runSingleShotTest(recordingDuration: duration, useSynthetic: synthAudio, modelPath: config.resolvedModelPath)
        return
    }
    
    if isTestPaste {
        print("🧪 Testing native CGEvent cursor paste in 3 seconds...")
        print("👉 Click into any text field (TextEdit, Notes, terminal, Obsidian) now!")
        for countdown in stride(from: 3, through: 1, by: -1) {
            print("   [\(countdown)...]")
            fflush(stdout)
            Thread.sleep(forTimeInterval: 1.0)
        }
        let testString = "Project Echo Cursor Paste Verified!"
        let success = TextInsertion.shared.pasteAtCursor(testString)
        if success {
            print("✅ Successfully pasted: \"\(testString)\"")
        } else {
            print("❌ Paste failed. Ensure Accessibility permission is granted.")
        }
        return
    }
    
    if isTestDump {
        print("🧪 Testing inbox dump mode...")
        OutputManager.shared.deliver(
            text: "Project Echo inbox dump test entry.",
            mode: .inboxDump,
            duration: 1.5,
            rtf: 0.15,
            config: config
        )
        print("✅ Inbox dump test written to: \(config.resolvedInboxDumpPath)")
        return
    }
    
    if isTestLoopback {
        runLoopbackTest(duration: duration)
        return
    }
    
 //--- DAEMON MODE ---
    print("=================================================================")
    print("🎙️ Project Echo: \(AppConfig.fullVersionString)")
    print("=================================================================")
    
 //1. Single-Instance Process Lock
    guard SingleInstanceGuard.shared.acquireLock() else {
        fputs("❌ Error: Another instance of Project Echo is already running. Exiting.\n", stderr)
        exit(1)
    }
    
 //2. Crash / Unclean Shutdown Detection
    CrashDetector.shared.checkAndMarkSessionStart()
    setupSignalHandling()
    
 //Show Launch Activity Overlay (Startup Transparency)
    let overlay = ActivityOverlayController.shared
    overlay.show(isShutdown: false, steps: [
        "Checking system permissions…",
        "Loading Whisper model onto Metal GPU…",
        "Registering global keyboard shortcuts…",
        "Echo ready for dictation"
    ])
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
 //3. Permissions Check
    print("🔍 Checking system permissions...")
    let micGranted = AudioCapture.checkMicrophonePermission()
    let axGranted = TextInsertion.checkAccessibilityPermission(prompt: false)
    if !micGranted {
        AppLogger.shared.info("Microphone permission not yet granted (handled in Onboarding or at first dictation).", subsystem: "Daemon")
    }
    if !axGranted {
        AppLogger.shared.info("Accessibility permission not yet granted (handled in Onboarding or at first paste).", subsystem: "Daemon")
    }
    overlay.completeStep(at: 0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
 //4. Initialize State Machine & WhisperEngine on Metal GPU
    print("🚀 Initializing state machine and loading Whisper model on Metal GPU...")
    do {
        try DictationStateMachine.shared.configure(with: config)
        print("✅ WhisperEngine ready on Metal GPU.")
        overlay.completeStep(at: 1)
    } catch {
        print("❌ Initialization failed: \(error.localizedDescription)")
        overlay.dismiss(animated: false)
        SingleInstanceGuard.shared.releaseLock()
        CrashDetector.shared.markCleanShutdown()
        exit(1)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    
 //5. Register Global Hotkeys
    print("\n⌨️ Registering Global Shortcuts:")
    print("   • Primary (\(config.primaryAction.title)):   [ \(config.isPrimaryShortcutBound ? config.primaryShortcut : "Disabled") ]")
    print("   • Secondary (\(config.secondaryAction.title)):   [ \(config.isSecondaryShortcutBound ? config.secondaryShortcut : "Disabled") ]")
    print("   • Safety Cutoff:               \(config.maxRecordSeconds)s (auto-stops long recordings)")
    
 //Config is the source of truth for hotkey bindings on every launch (FR-33/34) - see
 //HotkeyManager.applyConfiguredShortcuts's doc comment for why this runs before
 //registerShortcuts below.
    HotkeyManager.shared.applyConfiguredShortcuts(config)
    
    HotkeyManager.shared.registerShortcuts(
        onPrimary: { HotkeyRouter.handle(isPrimary: true) },
        onSecondary: { HotkeyRouter.handle(isPrimary: false) }
    )
    overlay.completeStep(at: 2)
    overlay.completeStep(at: 3)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    
 //6. Initialize UI Controllers (Menu Bar Status Item, Floating HUD, Preferences, Onboarding)
    let appState = AppState.shared
    let prefsController = PreferencesWindowController.shared
    prefsController.onQuit = {
        performGracefulShutdown("Cmd+Q from Preferences")
    }
    let onboardingController = OnboardingWindowController.shared
    onboardingController.onQuit = {
        performGracefulShutdown("Cmd+Q from Onboarding")
    }
    let hudController = FloatingHUDController(appState: appState)
    let statusItemManager = StatusItemManager(
        appState: appState,
        onOpenPreferences: {
            prefsController.showPreferences()
        },
        onQuit: {
            performGracefulShutdown("Quit Menu Action")
        }
    )
    
 //Auto-reveal the menu bar popover when the onboarding wizard completes
 //so first-time users immediately see where Echo lives in the menu bar.
    onboardingController.onFinish = { [weak statusItemManager] in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.activate(ignoringOtherApps: true)
            statusItemManager?.showPopover()
        }
    }
    
 //Smoothly dismiss startup overlay as UI becomes active
    overlay.dismiss(animated: true)
    
    let delegate = DaemonLifecycle()
    delegate.statusItemManager = statusItemManager
    delegate.hudController = hudController
    delegate.preferencesController = prefsController
    delegate.onboardingController = onboardingController
    delegate.appState = appState
    lifecycleDelegate = delegate
    
 //7. Check for First-Run Onboarding or Missing Model
    let isModelMissing = !FileManager.default.fileExists(atPath: config.resolvedModelPath)
    if !config.hasCompletedOnboarding || isModelMissing {
        AppLogger.shared.info("First launch or model missing; presenting onboarding wizard.", subsystem: "Daemon")
        overlay.dismiss(animated: false)
        onboardingController.showOnboarding()
    }
    
    DictationStateMachine.shared.addStateObserver { state in
        switch state {
        case .idle:
            print("🟢 [STATE: IDLE] Ready for dictation.")
        case .recording(let mode, _):
            print("🔴 [STATE: RECORDING] Capturing audio in RAM (\(mode.rawValue)). Press hotkey to finish.")
        case .starting(let mode, _):
            print("🔵 [STATE: STARTING] Initializing audio input source (\(mode.displayName))...")
        case .streaming(let sessionId, _):
            print("🔴 [STATE: STREAMING] Continuous live transcription active (Session: \(sessionId)).")
        case .finalizing(let sessionId, _):
            print("🟡 [STATE: FINALIZING] Flushing trailing audio and saving session (\(sessionId))...")
        case .transcribing(let mode):
            print("🟡 [STATE: TRANSCRIBING] Processing on Metal GPU (\(mode.rawValue))...")
        case .error(let reason):
            print("❌ [STATE: ERROR] \(reason)")
        }
    }
    
    print("🖥️ macOS Menu Bar icon, Floating HUD, and Preferences window active.")
    print("⚡ Project Echo is running in background. Press Ctrl+C to terminate.")
    
 //7. Enter macOS Event RunLoop
    let app = NSApplication.shared
    app.delegate = delegate
    AppState.setupApplicationIcon()
    app.setActivationPolicy(config.showDockIcon ? .regular : .accessory)
    
 //Configure main menu with Cmd+Q Quit so key equivalent routes application-wide
    let mainMenu = NSMenu()
    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
    appMenuItem.submenu = appMenu
    let quitItem = NSMenuItem(title: "Quit Echo", action: #selector(DaemonLifecycle.menuQuit), keyEquivalent: "q")
    quitItem.target = delegate
    appMenu.addItem(quitItem)
    app.mainMenu = mainMenu
    
    app.run()
}

MainActor.assumeIsolated {
    main()
}
