import Foundation

//MARK: - Single-Instance Enforcement Guard
///Ensures only one instance of Project Echo can execute at any time,
///preventing global hotkey collisions and microphone device conflicts.
public final class SingleInstanceGuard {
    public static let shared = SingleInstanceGuard()
    
    private let fileManager = FileManager.default
    private var lockFileDescriptor: Int32 = -1
    private let lockFileURL: URL
    
    private init() {
        let appSupportDir = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ProjectEcho", isDirectory: true)
        try? fileManager.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: nil)
        let isBeta = Bundle.main.bundleIdentifier?.lowercased().contains("beta") == true ||
            ProcessInfo.processInfo.processName.lowercased().contains("beta")
        let lockName = isBeta ? "echo-beta.lock" : "echo.lock"
        self.lockFileURL = appSupportDir.appendingPathComponent(lockName)
    }
    
 ///Attempts to acquire an exclusive non-blocking lock.
 ///Returns true if lock was acquired, or false if another instance is already running.
    @discardableResult
    public func acquireLock() -> Bool {
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            AppLogger.shared.error("Failed to open or create lock file at \(lockFileURL.path)", subsystem: "SingleInstanceGuard")
            return false
        }
        
 //Attempt non-blocking exclusive lock
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            AppLogger.shared.error("Another instance of Project Echo is already running! Aborting launch to prevent hotkey and audio collisions.", subsystem: "SingleInstanceGuard")
            return false
        }
        
        self.lockFileDescriptor = fd
        
 //Write our PID to the lock file.
        let lockContent = """
        PID: \(ProcessInfo.processInfo.processIdentifier)
        
        """
        ftruncate(fd, 0)
        lseek(fd, 0, SEEK_SET)
        if let data = lockContent.data(using: .utf8) {
            _ = data.withUnsafeBytes { ptr in
                write(fd, ptr.baseAddress, data.count)
            }
        }
        
        AppLogger.shared.info("Successfully acquired single-instance lock (PID: \(ProcessInfo.processInfo.processIdentifier))", subsystem: "SingleInstanceGuard")
        return true
    }
    
 ///Releases lock upon exit
    public func releaseLock() {
        if lockFileDescriptor >= 0 {
            flock(lockFileDescriptor, LOCK_UN)
            close(lockFileDescriptor)
            lockFileDescriptor = -1
 //deliberately NOT deleting the lock file here.
 //Unlinking a flock'd path while another process might be mid-open on the
 //same path is a classic lock-file race - a second instance's `open` +
 //`flock` could land on a freshly recreated inode at the same path instead
 //of the one it actually contended for, letting two processes each believe
 //they hold an exclusive lock. Leaving the (now-unlocked) file in place costs
 //nothing - the next launch's flock call works the same either way.
            AppLogger.shared.info("Released single-instance lock.", subsystem: "SingleInstanceGuard")
        }
    }
}
