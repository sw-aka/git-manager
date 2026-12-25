import Darwin
import Foundation

/// Lets one running copy use a data folder. Two copies would overwrite each other's list.
public enum InstanceLock {
    /// Takes the lock until this process ends. Waits a moment, because an updated app can start
    /// before the old one has quite ended. A folder that cannot hold a lock does not stop the app.
    public static func acquire(for store: Store = Store(), patience: TimeInterval = 3) -> Bool {
        guard let descriptor = open(in: store.directory) else { return true }
        let deadline = Date().addingTimeInterval(patience)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            // Some network disks have no locks.
            guard errno == EWOULDBLOCK || errno == EINTR else { return true }
            guard Date() < deadline else {
                close(descriptor)
                return false
            }
            usleep(100_000)
        }
        return true // The open descriptor is the lock; the system closes it with the process.
    }

    static func open(in directory: URL) -> Int32? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Close on exec: a git or ssh child must not keep the lock.
        let descriptor = Darwin.open(directory.appendingPathComponent("running.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        return descriptor < 0 ? nil : descriptor
    }
}
