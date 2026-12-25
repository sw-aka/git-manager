import Foundation

protocol GitRunner: Sendable {
    func run(args: [String], timeout: TimeInterval) async -> CommandResult
}

private enum NoninteractiveGitEnvironment {
    // Without BatchMode, SSH answers password prompts it cannot show with empty passwords, and
    // repeated background fetches could get the user blocked. GIT_SSH_COMMAND overrides
    // core.sshCommand, so it is set only for repositories without a command of their own.
    static let batchSSH = "GIT_SSH_COMMAND=ssh -o BatchMode=yes"
    static let assignments = [
        "GIT_TERMINAL_PROMPT=0",
        "GIT_ASKPASS=/usr/bin/false", "SSH_ASKPASS=/usr/bin/false", "SSH_ASKPASS_REQUIRE=never"
    ]

    static func applying(to inherited: [String: String]) -> [String: String] {
        var environment = inherited
        for assignment in assignments {
            let parts = assignment.split(separator: "=", maxSplits: 1)
            environment[String(parts[0])] = String(parts[1])
        }
        return environment
    }
}

private protocol ProcessGitRunner: GitRunner {
    var executor: ProcessExecutor { get }
    func command(args: [String], batchSSH: Bool) -> CommandInvocation
}

extension ProcessGitRunner {
    /// Runs Git; commands that may reach a Git server use SSH in batch mode unless the
    /// repository's configuration names its own SSH command. A merge can download files in a
    /// partial clone or with Git LFS.
    fileprivate func execute(args: [String], timeout: TimeInterval) async -> CommandResult {
        var batchSSH = false
        if let name = args.first, ["fetch", "merge", "push"].contains(name) {
            let configured = await executor.run(
                command(args: ["config", "--get", "core.sshCommand"], batchSSH: false), timeout: 15)
            // Git exits with 1 when the setting is absent.
            guard configured.succeeded || (configured.exitCode == 1 && !configured.timedOut) else { return configured }
            batchSSH = !configured.succeeded
        }
        var invocation = command(args: args, batchSSH: batchSSH)
        invocation.writesFiles = args.first == "merge"
        return await executor.run(invocation, timeout: timeout)
    }
}

struct LocalGitRunner: ProcessGitRunner {
    let path: String
    let executor: ProcessExecutor

    init(path: String, executor: ProcessExecutor = ProcessExecutor()) {
        self.path = path
        self.executor = ProcessExecutor(environment: NoninteractiveGitEnvironment.applying(to: executor.environment))
    }
    func command(args: [String], batchSSH: Bool = false) -> CommandInvocation {
        let git = "/usr/bin/git", arguments = ["-C", path] + args
        return batchSSH
            ? CommandInvocation(executable: "/usr/bin/env", arguments: [NoninteractiveGitEnvironment.batchSSH, git] + arguments)
            : CommandInvocation(executable: git, arguments: arguments)
    }
    func run(args: [String], timeout: TimeInterval = 15) async -> CommandResult {
        await execute(args: args, timeout: timeout)
    }
}

struct SSHGitRunner: ProcessGitRunner {
    let source: RemoteRepoSource
    let executor: ProcessExecutor

    init(source: RemoteRepoSource, executor: ProcessExecutor = ProcessExecutor()) {
        self.source = source.normalized
        self.executor = ProcessExecutor(environment: NoninteractiveGitEnvironment.applying(to: executor.environment))
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    static func directoryArgument(_ path: String) -> String {
        if path == "~" { return "~" }
        if path.hasPrefix("~/") { return "~/" + quote(String(path.dropFirst(2))) }
        return quote(path)
    }
    static func destination(_ host: String) -> String {
        let parts = host.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let hostname = String(parts.last!)
        guard hostname.hasPrefix("["), hostname.hasSuffix("]"), hostname.contains(":") else { return host }
        let username = parts.count == 2 ? String(parts[0]) + "@" : ""
        return username + String(hostname.dropFirst().dropLast())
    }
    func command(args: [String], batchSSH: Bool = false) -> CommandInvocation {
        let assignments = NoninteractiveGitEnvironment.assignments + (batchSSH ? [NoninteractiveGitEnvironment.batchSSH] : [])
        return shellCommand((["env"] + assignments + ["git"] + args).map(Self.quote))
    }
    /// Runs already quoted words in the source directory on the remote host.
    func shellCommand(_ quotedWords: [String]) -> CommandInvocation {
        // -- ends SSH options BEFORE the host; putting it after the host runs it remotely.
        var arguments = [
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
            "-o", "ControlMaster=auto", "-o", "ControlPath=" + SSHControlMasters.controlPath,
            "-o", "ControlPersist=" + String(SSHControlMasters.persistSeconds)
        ]
        if let port = source.port { arguments += ["-p", String(port)] }
        let remoteCommand = "cd " + Self.directoryArgument(source.path) + " && " + quotedWords.joined(separator: " ")
        arguments += ["--", Self.destination(source.host), remoteCommand]
        return CommandInvocation(executable: "/usr/bin/ssh", arguments: arguments)
    }
    func run(args: [String], timeout: TimeInterval = 15) async -> CommandResult {
        do { try source.validate() } catch {
            return CommandResult(stdout: "", stderr: error.localizedDescription, exitCode: -1)
        }
        return await execute(args: args, timeout: timeout)
    }
}
