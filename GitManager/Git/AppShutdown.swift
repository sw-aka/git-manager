import CryptoKit
import Foundation
import Synchronization

/// SSH connection sharing for remote repositories. A master connection stays
/// alive in the background for `persistSeconds` after its last use, so quitting
/// the app must close the masters explicitly. Each run of the app has its own
/// folder, so quitting one instance never closes another instance's connections.
enum SSHControlMasters {
    static let persistSeconds = 300
    /// A new folder only this user can open, so nobody else can plant a socket in it.
    /// The per-user temporary folder is too long for a socket path. Nil if /tmp is not writable.
    /// macOS removes empty folders from /tmp after three days, so a missing one is made again:
    /// without it, every SSH command would connect and then fail.
    static var directory: String? {
        folder.withLock { current in
            if let path = current, isOwnFolder(path) { return path }
            var template = Array("/tmp/gitmanager-ssh-XXXXXX".utf8CString)
            current = mkdtemp(&template).map { String(cString: $0) }
            return current
        }
    }
    /// The folder in use, without making one.
    static var existingDirectory: String? { folder.withLock { $0 } }
    private static let folder = Mutex<String?>(nil)

    /// After a removal, somebody else could have taken the name.
    private static func isOwnFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// `%C` covers the resolved host, port and user, but two SSH aliases can share those and
    /// still reach different machines, so the exact host spelling is part of the name.
    static func controlPath(host: String) -> String {
        guard let directory else { return "none" }
        let hash = SHA256.hash(data: Data(host.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return directory + "/%C-" + hash
    }

    static func sockets(in directory: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.sorted().map { (directory as NSString).appendingPathComponent($0) }
    }

    /// Asks the master behind `socket` to exit. The user's ssh config is ignored and
    /// the host name is a placeholder: `-S` names the socket directly, and `-O exit`
    /// only talks to that local socket.
    static func exitCommand(socket: String) -> CommandInvocation {
        CommandInvocation(executable: "/usr/bin/ssh", arguments: [
            "-F", "/dev/null", "-o", "BatchMode=yes", "-S", socket, "-O", "exit", "--", "gitmanager-control"
        ])
    }
}

public enum AppShutdown {
    /// Call when the app is about to quit: no new merge starts. Returns whether one is still writing files.
    public static func mustWaitForMerge() -> Bool { ProcessExecutor.refuseMerges() }
    public static var isMerging: Bool { ProcessExecutor.isMerging }

    /// Stops every Git and SSH process the app started, including background SSH
    /// master connections, waiting at most `timeout` seconds. Call when the app quits.
    /// No new command starts afterwards, so no new master can appear once the sockets are listed.
    public static func stopChildProcesses(timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        ProcessExecutor.beginShutdown()
        let directory = SSHControlMasters.existingDirectory
        if let directory { exitControlMasters(in: directory, timeout: timeout) }
        // Git removes its lock files when it is asked to stop; killed at once, it leaves them behind.
        ProcessExecutor.waitForCommands(until: deadline)
        ProcessExecutor.killRemainingCommands()
        // Removes the folder only when it is empty.
        if let directory { rmdir(directory) }
    }

    static func exitControlMasters(in directory: String, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        var processes: [Process] = []
        for socket in SSHControlMasters.sockets(in: directory) {
            let command = SSHControlMasters.exitCommand(socket: socket)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil { processes.append(process) }
        }
        while processes.contains(where: \.isRunning), Date() < deadline {
            _ = poll(nil, 0, 10)
        }
        for process in processes where process.isRunning { process.terminate() }
    }
}
