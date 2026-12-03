import Foundation
import ServiceManagement

///Helper for managing Launch at Login registration with macOS via SMAppService.
public enum LaunchAtLoginHelper {
 ///Indicates whether the current process is running inside an application bundle (.app)
    public static var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app" ||
        Bundle.main.bundlePath.hasSuffix(".app")
    }

 ///Checks if the app is currently registered and enabled to launch at login.
    public static var isEnabled: Bool {
        guard isAppBundle else { return false }
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

 ///Synchronizes the desired launch-at-login state with macOS SMAppService.
 ///Safely no-ops when running outside a bundled.app (e.g. swift test or CLI debug).
    public static func sync(enabled: Bool) {
        guard isAppBundle else {
            AppLogger.shared.info("Skipping SMAppService sync: running outside an .app bundle (\(Bundle.main.bundlePath))", subsystem: "LaunchAtLogin")
            return
        }

        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            do {
                if enabled {
                    if service.status == .requiresApproval {
                        AppLogger.shared.warn("SMAppService requires user approval in macOS System Settings -> Login Items", subsystem: "LaunchAtLogin")
                        SMAppService.openSystemSettingsLoginItems()
                    } else if service.status != .enabled {
                        try service.register()
                        AppLogger.shared.info("Registered Echo with SMAppService for Launch at Login (status: \(service.status.rawValue))", subsystem: "LaunchAtLogin")
                        if service.status == .requiresApproval {
                            AppLogger.shared.warn("SMAppService requires user approval in macOS System Settings -> Login Items", subsystem: "LaunchAtLogin")
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                } else {
                    if service.status == .enabled || service.status == .requiresApproval {
                        try service.unregister()
                        AppLogger.shared.info("Unregistered Echo from SMAppService for Launch at Login (status: \(service.status.rawValue))", subsystem: "LaunchAtLogin")
                    }
                }
            } catch {
                AppLogger.shared.error("Failed to update Launch at Login: \(error.localizedDescription) (status: \(service.status.rawValue))", subsystem: "LaunchAtLogin", error: error)
            }
        }
    }
}
