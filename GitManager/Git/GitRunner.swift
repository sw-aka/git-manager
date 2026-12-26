import Foundation

protocol GitRunner: Sendable {
    func run(args: [String], timeout: TimeInterval) async -> CommandResult
}

private enum NoninteractiveGitEnvironment {
    // Without BatchMode, SSH answers password prompts it cannot show with empty passwords, and
    // repeated background fetches could get the user blocked. GIT_SSH_COMMAND overrides
    // core.sshCommand, so it is set only for repositories without a command of their own.
    // The keepalives end a stalled transfer long before the command's own time limit.
    static let batchSSH = "GIT_SSH_COMMAND=ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
    // GIT_OPTIONAL_LOCKS=0 keeps a background status from taking index.lock, which would
    // make the user's own Git commands fail. The low speed limits end stalled HTTP transfers.
    // LANGUAGE keeps Git's messages in English, so that known errors are recognised. Unlike LC_ALL
    // it leaves the character set alone, which hooks and filters need for file names.
    static let assignments = [
        "GIT_TERMINAL_PROMPT=0", "GCM_INTERACTIVE=false",
        "GIT_ASKPASS=/usr/bin/false", "SSH_ASKPASS=/usr/bin/false", "SSH_ASKPASS_REQUIRE=never",
        "GIT_OPTIONAL_LOCKS=0", "GIT_HTTP_LOW_SPEED_LIMIT=1", "GIT_HTTP_LOW_SPEED_TIME=60",
        "LANGUAGE=en"
    ]

    // Set in the user's shell, these make Git work on another repository than the listed one, or on wrong
    // data about it. GIT_CONFIG changes only what `git config` reads, so the checks before a push would not
    // see the settings of the repository. GIT_CONFIG_GLOBAL, GIT_CONFIG_COUNT and the like apply to every
    // command alike and stay.
    static let redirections = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE",
        "GIT_CONFIG", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_REFERENCE_BACKEND", "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE",
        "GIT_REPLACE_REF_BASE"
    ]

    static func applying(to inherited: [String: String]) -> [String: String] {
        var environment = inherited.filter { !redirections.contains($0.key) }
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
    /// Git's own result, without anything else the command printed.
    func gitResult(of result: CommandResult) -> CommandResult
}

extension ProcessGitRunner {
    /// Runs Git; commands that may reach a Git server (a merge does for Git LFS and in partial
    /// clones, diff-tree in those without folder lists) use SSH in batch mode unless the
    /// repository's configuration names its own SSH command.
    fileprivate func execute(args: [String], timeout: TimeInterval) async -> CommandResult {
        var batchSSH = false
        if let name = args.first, ["fetch", "merge", "push", "ls-remote", "diff-tree"].contains(name), args.dropFirst().first != "--get-url" {
            let configured = gitResult(of: await executor.run(
                command(args: ["config", "--get", "core.sshCommand"], batchSSH: false), timeout: 15))
            // Git exits with 1 when the setting is absent.
            guard configured.succeeded || (configured.exitCode == 1 && !configured.timedOut) else { return configured }
            batchSSH = !configured.succeeded
        }
        var invocation = command(args: args, batchSSH: batchSSH)
        invocation.writesFiles = args.first == "merge"
        return gitResult(of: await executor.run(invocation, timeout: timeout))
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
    func gitResult(of result: CommandResult) -> CommandResult { result }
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

    /// One word for the login shell of the host, whichever that is. Besides the quote, two characters
    /// stay outside the single quotes: fish treats a backslash inside them as an escape, and tcsh a "!"
    /// as a history reference. Fish 3.1 still misreads a backslash, so the app's own Git commands have none.
    static func quote(_ value: String) -> String {
        var quoted = "'"
        for scalar in value.unicodeScalars {
            if scalar == "'" || scalar == "\\" || scalar == "!" { quoted += "'\\\(scalar)'" }
            else { quoted.unicodeScalars.append(scalar) }
        }
        return quoted + "'"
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
    /// Printed on the host right before Git starts. Start files of the login shell may print text of their
    /// own first; it would hide the first Git setting or look like a changed file.
    /// The command spells it in two parts, so a host that prints the command itself does not match.
    static let outputMarker = "git-manager-output:"

    func command(args: [String], batchSSH: Bool = false) -> CommandInvocation {
        let assignments = NoninteractiveGitEnvironment.assignments + (batchSSH ? [NoninteractiveGitEnvironment.batchSSH] : [])
        // A command run over SSH gets a short PATH; without Homebrew, git-lfs is missing and a merge stops half-way.
        let start = "unset " + NoninteractiveGitEnvironment.redirections.joined(separator: " ") + "; export PATH=\"$PATH:" + ProcessExecutor.toolDirectories.joined(separator: ":")
            + "\"; printf %s-output: git-manager && printf %s-output: git-manager >&2 && exec \"$@\""
        return shellCommand((["sh", "-c", start, "sh", "env"] + assignments + ["git"] + args).map(Self.quote))
    }
    /// Drops everything printed before Git started. Without the marker Git never ran, or its output was
    /// cut off: no output is passed on, and neither success nor an exit code that means something when it
    /// comes from Git. On standard error, where a proxy command also writes, text stays unless both markers came.
    func gitResult(of result: CommandResult) -> CommandResult {
        // Compared as bytes: as characters, the marker could merge with what follows it.
        func afterMarker(_ text: String) -> String? {
            let data = Data(text.utf8)
            return data.range(of: Data(Self.outputMarker.utf8)).map { String(decoding: data[$0.upperBound...], as: UTF8.self) }
        }
        if let output = afterMarker(result.stdout) {
            return CommandResult(stdout: output, stderr: afterMarker(result.stderr) ?? result.stderr,
                                 exitCode: result.exitCode, timedOut: result.timedOut, truncated: result.truncated)
        }
        var message = result.stderr.replacingOccurrences(of: Self.outputMarker, with: "", options: .literal)
        let silent = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !result.timedOut, result.exitCode == 0 || silent {
            // Disabled accounts, for example, explain themselves on standard output.
            let printed = silent ? String(result.stdout.prefix(500)) : message
            // Cut off output may have held the marker, so a push may have been made.
            let reason = result.truncated ? "The output of \(source.host) could not be read completely. The Git command may have run"
                : "\(source.host) did not run the Git command"
            message = "\(reason) (exit \(result.exitCode)).\n" + printed
        }
        // 255 is SSH's own failure, which callers tell apart from one of Git's.
        return CommandResult(stdout: "", stderr: message, exitCode: result.exitCode == 255 ? 255 : -1,
                             timedOut: result.timedOut, truncated: result.truncated)
    }
    /// Runs already quoted words in the source directory on the remote host.
    func shellCommand(_ quotedWords: [String]) -> CommandInvocation {
        // -- ends SSH options BEFORE the host; putting it after the host runs it remotely.
        var arguments = [
            // Settings for interactive sessions: a terminal would change line ends and mix errors into the
            // output, the other two would not run the command or not wait for it.
            "-T", "-o", "SessionType=default", "-o", "ForkAfterAuthentication=no",
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
            "-o", "ControlMaster=auto", "-o", "ControlPath=" + SSHControlMasters.controlPath(host: source.host),
            "-o", "ControlPersist=" + String(SSHControlMasters.persistSeconds),
            // Notice a shared connection that died during sleep or a network change. SSH gives up after
            // interval x (count + 1), 12 s; past the 15 s limit of short commands, they would all fail first.
            "-o", "ServerAliveInterval=4", "-o", "ServerAliveCountMax=2",
            // More settings for interactive sessions: the first makes every
            // command fail, the second would keep the user's forwarded ports busy.
            "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes"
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
