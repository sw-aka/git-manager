import Foundation

/// SSH connection sharing for remote repositories. A master connection stays
/// alive in the background for `persistSeconds` after its last use, so quitting
/// the app must close the masters explicitly. Socket names include this process's
/// ID, so quitting one instance never closes another instance's connections.
enum SSHControlMasters {
    static let directory = "/tmp"
    static let persistSeconds = 300
    static let socketPrefix = "gitmanager-ssh-\(getpid())-"
    static var controlPath: String { directory + "/" + socketPrefix + "%C" }

    /// Control sockets in `directory` that this app's naming scheme created.
    static func sockets(in directory: String = directory, prefix socketPrefix: String = socketPrefix) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasPrefix(socketPrefix) && $0.count > socketPrefix.count }
            .sorted()
            .map { (directory as NSString).appendingPathComponent($0) }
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
        ProcessExecutor.beginShutdown()
        exitControlMasters(in: SSHControlMasters.directory, timeout: timeout)
        ProcessExecutor.killRemainingCommands()
    }

    static func exitControlMasters(in directory: String, prefix: String = SSHControlMasters.socketPrefix,
                                   timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        var processes: [Process] = []
        for socket in SSHControlMasters.sockets(in: directory, prefix: prefix) {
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
