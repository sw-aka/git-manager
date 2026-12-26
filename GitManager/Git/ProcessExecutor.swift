import Foundation
import Darwin
import Synchronization

struct CommandInvocation: Equatable, Sendable {
    let executable: String
    let arguments: [String]
    /// A merge: stopping it halfway leaves a half-written working tree, so quitting waits for it.
    var writesFiles = false
}

public struct CommandResult: Equatable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public var timedOut = false
    public var truncated = false
    public var succeeded: Bool { exitCode == 0 && !timedOut }
    public var failureMessage: String {
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines).keepingBothEnds()
            .writingOutHiddenCharacters(keepingLines: true)
        if timedOut { return "Command timed out.\(detail.isEmpty ? "" : "\n" + detail)" }
        return detail.isEmpty ? "Command failed (exit \(exitCode))." : detail
    }
}

// The descriptor lock serializes every read/poll/close. The state lock lets the
// executor request a stop even when the drain is polling or continuously reading.
final class CapturedStream: @unchecked Sendable {
    let pipe = Pipe()
    /// Of messages, the last lines matter most: they say what failed.
    private let keepsEnd: Bool
    private let descriptorLock = NSLock()
    private let stateLock = NSLock()
    private var closed = false
    private var stopRequested = false
    private var finishDeadline: DispatchTime?
    private var data = Data()
    private var end = Data()
    private static let endLength = 64 * 1024
    private var truncated = false
    // Everything the command wrote has been read. Otherwise the output is reported
    // as truncated: an unread status must never look like a clean repository.
    private var complete = false

    private enum ReadStep { case bytes(Int), idle, retry, end }

    init(keepsEnd: Bool = false) { self.keepsEnd = keepsEnd }

    func finish(at deadline: DispatchTime) { stateLock.withLock { finishDeadline = deadline } }

    func close() {
        stateLock.withLock { stopRequested = true }
        descriptorLock.withLock {
            guard !closed else { return }
            closed = true
            stateLock.withLock { if !complete { truncated = true } }
            try? pipe.fileHandleForReading.close()
        }
    }

    func drain() {
        defer { close() }
        let prepared = descriptorLock.withLock {
            guard !closed else { return false }
            let descriptor = pipe.fileHandleForReading.fileDescriptor
            let flags = fcntl(descriptor, F_GETFL)
            return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0
        }
        guard prepared else { return }
        var buffer = [UInt8](repeating: 0, count: 16384)
        while !stateLock.withLock({ stopRequested || finishDeadline.map { DispatchTime.now() >= $0 } == true }) {
            // Checked before reading: only an empty pipe after the command ended means nothing is left.
            let ended = stateLock.withLock { finishDeadline != nil }
            switch read(into: &buffer) {
            case .bytes(let count):
                stateLock.withLock {
                    guard !stopRequested else { return }
                    let kept = min(count, ProcessExecutor.maximumCapturedBytes - data.count)
                    if kept > 0 { data.append(buffer, count: kept) }
                    guard kept < count else { return }
                    truncated = true
                    guard keepsEnd else { return }
                    end.append(contentsOf: buffer[max(kept, 0)..<count])
                    if end.count > 4 * Self.endLength { end = Data(end.suffix(Self.endLength)) }
                }
                // Keep reading/discarding excess bytes so the child cannot block
                // on a full pipe. Check the total grace deadline on EVERY read.
            case .idle:
                if ended {
                    stateLock.withLock { complete = true }
                    return
                }
                descriptorLock.withLock {
                    guard !closed else { return }
                    var pending = pollfd(fd: pipe.fileHandleForReading.fileDescriptor,
                                         events: Int16(POLLIN | POLLHUP), revents: 0)
                    _ = poll(&pending, 1, 50)
                }
            case .retry: continue
            case .end:
                stateLock.withLock { complete = true }
                return
            }
        }
    }

    private func read(into buffer: inout [UInt8]) -> ReadStep {
        descriptorLock.withLock {
            guard !closed else { return .end }
            let count = Darwin.read(pipe.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 { return .bytes(count) }
            if count == 0 { return .end }
            if errno == EINTR { return .retry }
            return errno == EAGAIN || errno == EWOULDBLOCK ? .idle : .end
        }
    }

    func string() -> String {
        stateLock.withLock {
            if !truncated { return String(decoding: data, as: UTF8.self) }
            let marker = Data(ProcessExecutor.truncationMarker.utf8)
            let end = end.suffix(Self.endLength)
            var marked = Data(data.prefix(ProcessExecutor.maximumCapturedBytes - marker.count - end.count))
            marked.append(marker)
            marked.append(end)
            return String(decoding: marked, as: UTF8.self)
        }
    }

    var wasTruncated: Bool { stateLock.withLock { truncated } }
}

private final class ProcessCapture: Sendable {
    private let outputStream = CapturedStream()
    private let errorStream = CapturedStream(keepsEnd: true)
    var stdout: Pipe { outputStream.pipe }
    var stderr: Pipe { errorStream.pipe }

    func drainOutput() { outputStream.drain() }
    func drainError() { errorStream.drain() }

    func finishAndWait(for drains: DispatchGroup) {
        let deadline = DispatchTime.now() + .milliseconds(500)
        outputStream.finish(at: deadline)
        errorStream.finish(at: deadline)
        _ = drains.wait(timeout: deadline + .milliseconds(100))
        // Also handles drain blocks not yet scheduled by Dispatch. Closing shares
        // the descriptor lock with reads and bounded polls; no stale FD can be used.
        outputStream.close()
        errorStream.close()
    }

    func strings() -> (String, String) { (outputStream.string(), errorStream.string()) }
    var wasTruncated: Bool { outputStream.wasTruncated || errorStream.wasTruncated }
}

struct ProcessExecutor: Sendable {
    static let maximumCapturedBytes = 4 * 1024 * 1024
    static let truncationMarker = "\n[output truncated]\n"
    let environment: [String: String]
    private static let executionQueue = DispatchQueue(label: "com.alldeploy.gitmanager.processes", qos: .utility, attributes: .concurrent)
    private static let limiter = WorkLimiter(limit: 6)
    // Process groups whose leader is spawned and not yet reaped. Spawning, reaping
    // and removal happen under the same lock as shutdown signalling, so a group ID
    // is never signalled after its leader could have been reused, and no command
    // can start once the app has begun quitting.
    private struct ActiveGroups {
        var groups: [pid_t: CommandInvocation] = [:]
        var refusesMerges = false
        /// Killed, but still held by the system, for example by a disk that does not answer.
        var unreaped: Set<pid_t> = []
        var shuttingDown = false
        var isMerging: Bool { groups.values.contains(where: \.writesFiles) }
    }
    private static let active = Mutex(ActiveGroups())
    static let shutdownMessage = "Git Manager is quitting."

    init(environment: [String: String] = ProcessExecutor.userEnvironment) {
        self.environment = environment
    }

    static let userEnvironment = withToolDirectories(ProcessInfo.processInfo.environment)
    static let toolDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    /// Apps opened from Finder get a PATH without Homebrew. Git then cannot find
    /// git-lfs, stops a pull half-way and leaves the changed files behind.
    static func withToolDirectories(_ inherited: [String: String]) -> [String: String] {
        var environment = inherited
        var directories = (inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        directories += toolDirectories.filter { !directories.contains($0) }
        environment["PATH"] = directories.joined(separator: ":")
        return environment
    }

    // Only accessed on executionQueue. Finder's missing agent variable is recovered
    // once without blocking the main actor or a Swift cooperative-pool thread.
    private static let agentSocket: String? = {
        let result = execute(
            CommandInvocation(executable: "/bin/launchctl", arguments: ["getenv", "SSH_AUTH_SOCK"]),
            timeout: 2, environment: userEnvironment
        )
        let socket = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.succeeded && !socket.isEmpty ? socket : nil
    }()

    func run(_ command: CommandInvocation, timeout: TimeInterval) async -> CommandResult {
        await Self.limiter.acquire()
        let result = await withCheckedContinuation { continuation in
            Self.executionQueue.async {
                var environment = self.environment
                if environment["SSH_AUTH_SOCK", default: ""].isEmpty, let socket = Self.agentSocket {
                    environment["SSH_AUTH_SOCK"] = socket
                }
                continuation.resume(returning: Self.execute(command, timeout: timeout, environment: environment))
            }
        }
        await Self.limiter.release()
        return result
    }

    private static func execute(
        _ command: CommandInvocation, timeout: TimeInterval, environment: [String: String]
    ) -> CommandResult {
        guard !([command.executable] + command.arguments).contains(where: { $0.contains("\0") }) else {
            return CommandResult(stdout: "", stderr: "Command arguments cannot contain NUL bytes.", exitCode: -1)
        }
        let capture = ProcessCapture()
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { return spawnFailure(code) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        code = posix_spawnattr_init(&attributes)
        guard code == 0 else { return spawnFailure(code) }
        defer { posix_spawnattr_destroy(&attributes) }

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        for signal in [SIGTERM, SIGINT, SIGPIPE] { sigaddset(&defaultSignals, signal) }
        let setup = [
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)),
            posix_spawnattr_setpgroup(&attributes, 0),
            posix_spawnattr_setsigmask(&attributes, &emptyMask),
            posix_spawnattr_setsigdefault(&attributes, &defaultSignals),
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_adddup2(&actions, capture.stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&actions, capture.stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        ]
        if let failure = setup.first(where: { $0 != 0 }) { return spawnFailure(failure) }
        for handle in [capture.stdout.fileHandleForReading, capture.stdout.fileHandleForWriting,
                       capture.stderr.fileHandleForReading, capture.stderr.fileHandleForWriting]
            where handle.fileDescriptor > STDERR_FILENO {
            code = posix_spawn_file_actions_addclose(&actions, handle.fileDescriptor)
            guard code == 0 else { return spawnFailure(code) }
        }

        var pid: pid_t = 0
        let argumentValues = [command.executable] + command.arguments
        let environmentValues = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let isAllowed: Bool = active.withLock { state in
            guard !state.shuttingDown, !(state.refusesMerges && command.writesFiles) else { return false }
            state.unreaped = state.unreaped.filter { waitpid($0, nil, WNOHANG) == 0 }
            code = withCStringArray(argumentValues) { argv in
                withCStringArray(environmentValues) { envp in
                    command.executable.withCString {
                        posix_spawn(&pid, $0, &actions, &attributes, argv, envp)
                    }
                }
            }
            if code == 0 { state.groups[pid] = command }
            return true
        }
        guard isAllowed else { return CommandResult(stdout: "", stderr: shutdownMessage, exitCode: -1) }
        guard code == 0 else { return spawnFailure(code) }
        // The parent must close its write ends so normal child exit produces EOF.
        try? capture.stdout.fileHandleForWriting.close()
        try? capture.stderr.fileHandleForWriting.close()
        let drains = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: drains) { capture.drainOutput() }
        DispatchQueue.global(qos: .utility).async(group: drains) { capture.drainError() }

        let started = DispatchTime.now(), deadline = started + max(0, timeout)
        var status: Int32 = 0
        var timedOut = false
        while true {
            let (waited, failure) = active.withLock { state in
                let waited = waitpid(pid, &status, WNOHANG)
                let failure = errno
                if waited == pid || (waited == -1 && failure != EINTR) { state.groups[pid] = nil }
                return (waited, failure)
            }
            if waited == pid { break }
            if waited == -1 && failure != EINTR {
                capture.finishAndWait(for: drains)
                return spawnFailure(failure)
            }
            if DispatchTime.now() >= deadline {
                timedOut = true
                // SETPGROUP makes the PID the group ID atomically before exec.
                // Keep the leader unreaped during grace so this ID cannot be reused.
                kill(-pid, SIGTERM)
                let grace = DispatchTime.now() + 2
                while DispatchTime.now() < grace { _ = poll(nil, 0, 10) }
                // Always kill the group, even if its leader exited on SIGTERM.
                kill(-pid, SIGKILL)
                active.withLock { $0.groups[pid] = nil }
                // Not even SIGKILL ends a process that waits for a dead disk. Waiting longer
                // would keep this command's place in the queue for good.
                let limit = DispatchTime.now() + 2
                var waited = waitpid(pid, &status, WNOHANG)
                while waited == 0 || (waited == -1 && errno == EINTR), DispatchTime.now() < limit {
                    _ = poll(nil, 0, 10)
                    waited = waitpid(pid, &status, WNOHANG)
                }
                if waited == 0 {
                    active.withLock { _ = $0.unreaped.insert(pid) }
                    status = SIGKILL
                }
                break
            }
            // Most commands end at once; looking less often at long ones lets the Mac rest.
            _ = poll(nil, 0, DispatchTime.now() < started + 1 ? 10 : 50)
        }
        capture.finishAndWait(for: drains)
        let (stdout, stderr) = capture.strings()
        let signal = status & 0x7f
        // As in a shell: a plain 1 means to callers that a Git setting is absent.
        let exitCode = signal == 0 ? (status >> 8) & 0xff : 128 + signal
        return CommandResult(stdout: stdout, stderr: stderr, exitCode: exitCode, timedOut: timedOut, truncated: capture.wasTruncated)
    }

    /// Lets no new merge start and returns whether one is still running.
    static func refuseMerges() -> Bool {
        active.withLock { state in
            state.refusesMerges = true
            return state.isMerging
        }
    }
    static var isMerging: Bool { active.withLock { $0.isMerging } }

    /// Used when the app quits: refuses every later command and sends SIGTERM to
    /// every running command's process group, so no Git or SSH child outlives the
    /// app. Each interrupted run then returns normally.
    static func beginShutdown() {
        active.withLock { state in
            state.shuttingDown = true
            for group in state.groups.keys { kill(-group, SIGTERM) }
        }
    }

    static func waitForCommands(until deadline: Date) {
        while active.withLock({ !$0.groups.isEmpty }), Date() < deadline { _ = poll(nil, 0, 10) }
    }

    /// Sends SIGKILL to every process group still running; the last step of quitting.
    static func killRemainingCommands() {
        active.withLock { state in
            for group in state.groups.keys { kill(-group, SIGKILL) }
        }
    }

    private static func spawnFailure(_ code: Int32) -> CommandResult {
        CommandResult(stdout: "", stderr: String(cString: strerror(code)), exitCode: -1)
    }

    private static func withCStringArray<T>(
        _ values: [String], body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> T
    ) -> T {
        var pointers = values.map { strdup($0) } + [nil]
        defer { for pointer in pointers { free(pointer) } }
        return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }
}
