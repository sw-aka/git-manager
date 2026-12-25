import Foundation

public struct RepoSnapshot: Sendable {
    public var status: RepoStatus
    public var commits: [Commit]
}

public struct SyncOutcome: Sendable {
    public let result: CommandResult
    public let snapshot: RepoSnapshot
}

public struct RepoService: Sendable {
    let runner: any GitRunner
    private static let statusArguments = ["status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"]
    private static let incompleteStatusMessage = "Status output was truncated. Changed-file count is a lower bound. Sync is disabled because unmerged files may be missing."

    init(runner: any GitRunner) { self.runner = runner }
    public init(location: RepoLocation) {
        switch location.source {
        case .local: runner = LocalGitRunner(path: location.path)
        case .remote(var source):
            source.path = location.path
            runner = SSHGitRunner(source: source)
        }
    }

    public func snapshot(lastFetch: Date? = nil, operationError: String? = nil) async -> RepoSnapshot {
        let result = await runner.run(args: Self.statusArguments, timeout: 15)
        guard result.succeeded else {
            var status = RepoStatus()
            status.lastFetch = lastFetch
            status.error = [operationError, result.failureMessage].compactMap { $0 }.joined(separator: "\n")
            return RepoSnapshot(status: status, commits: [])
        }
        var status = GitParser.status(result.stdout, truncated: result.truncated)
        status.lastFetch = lastFetch
        var errors = [operationError].compactMap { $0 }
        if result.truncated { errors.append(Self.incompleteStatusMessage) }
        let remotes = await runner.run(args: ["remote"], timeout: 15)
        if remotes.succeeded {
            status.hasOrigin = remotes.stdout.split(separator: "\n").contains("origin")
        } else { errors.append(remotes.failureMessage) }

        var unpushed = Set<String>()
        if !status.isUnborn {
            let revision = status.upstream == nil ? "HEAD" : "@{u}..HEAD"
            let pending = await runner.run(args: ["rev-list", revision], timeout: 15)
            if pending.succeeded {
                unpushed = Set(pending.stdout.split(separator: "\n").map(String.init))
            } else {
                errors.append(pending.failureMessage)
            }
        }
        var commits: [Commit] = []
        if !status.isUnborn {
            let log = await runner.run(args: [
                "log", "--no-color", "--no-show-signature", "-n", "20",
                "--format=%H%x00%s%x00%an%x00%aI%x00%x1e"
            ], timeout: 15)
            if log.succeeded { commits = GitParser.commits(log.stdout, unpushed: unpushed) }
            else { errors.append(log.failureMessage) }
        }
        status.error = errors.isEmpty ? nil : errors.joined(separator: "\n")
        return RepoSnapshot(status: status, commits: commits)
    }

    public func fetch() async -> CommandResult {
        let refspecs = await fetchRefspecs()
        if let problem = refspecs.problem { return problem }
        return await run(["fetch", refspecs.onlyTracking ? "--prune" : "--no-prune", "--no-prune-tags"], newer: "--no-prune-tags")
    }

    /// Runs Git again without `newer` when the host's Git is too old to know that option. Git rejects
    /// an unknown option before it does anything, and such a version lacks what the option turns off.
    private func run(_ args: [String], newer: String, timeout: TimeInterval = 60) async -> CommandResult {
        let result = await runner.run(args: args, timeout: timeout)
        guard result.exitCode == 129, result.stderr.contains(newer.dropFirst(2)) else { return result }
        return await runner.run(args: args.filter { $0 != newer }, timeout: timeout)
    }

    private static func refusal(_ message: String) -> CommandResult {
        CommandResult(stdout: "", stderr: message, exitCode: -1)
    }

    /// Checks where the configured fetches write. A forced refspec into refs/heads would drop
    /// unpushed commits, and pruning deletes refs of any other kind that the server does not have.
    private func fetchRefspecs() async -> (problem: CommandResult?, onlyTracking: Bool) {
        let config = await runner.run(args: ["config", "-z", "--get-regexp", #"^remote\..*\.fetch$"#], timeout: 15)
        // Git exits with 1 when nothing is configured.
        guard config.succeeded || (config.exitCode == 1 && !config.timedOut) else { return (config, false) }
        guard !config.truncated else {
            return (Self.refusal("The fetch settings could not be read completely. Nothing was fetched."), false)
        }
        var onlyTracking = true
        for entry in config.stdout.split(separator: "\0") {
            guard let refspec = entry.split(separator: "\n").last, let colon = refspec.lastIndex(of: ":") else { continue }
            let destination = refspec[refspec.index(after: colon)...]
            if destination.isEmpty || destination.hasPrefix("refs/remotes/") { continue }
            onlyTracking = false
            let start = destination.prefix { $0 != "*" }
            let writesBranches = start.hasPrefix("refs/heads/") || !start.hasPrefix("refs/")
                || (start.count < destination.count && "refs/heads/".hasPrefix(start))
            if refspec.hasPrefix("+") && writesBranches {
                return (Self.refusal("The fetch setting \(refspec) overwrites local branches and could drop commits that were not pushed. Nothing was fetched, pulled or pushed. Remove the setting or use Git in Terminal."), false)
            }
        }
        return (nil, onlyTracking)
    }

    /// Why a plain `git push` of this branch could send, overwrite or delete anything else on the server.
    private func pushProblem(for branch: String) async -> String? {
        let config = await runner.run(args: [
            "config", "-z", "--get-regexp",
            #"^(push\.default|remote\.pushdefault|remote\..*\.(push|mirror)|branch\..*\.(remote|pushremote|merge))$"#
        ], timeout: 15)
        // Git exits with 1 when nothing is configured.
        guard config.succeeded || (config.exitCode == 1 && !config.timedOut) else { return config.failureMessage }
        let unread = "The push settings could not be read completely. Nothing was pulled or pushed."
        if config.truncated { return unread }
        var values: [String: [String]] = [:]
        // A shell start file on an SSH host may print text before the first name.
        let name = #/(?:push\.default|remote\.pushdefault|remote\..*\.(?:push|mirror)|branch\..*\.(?:remote|pushremote|merge))(?=\n|$)/#
        for (index, entry) in (config.succeeded ? config.stdout.split(separator: "\0") : []).enumerated() {
            guard let start = index == 0 ? entry.firstMatch(of: name)?.range.lowerBound : entry.startIndex else { return unread }
            let parts = entry[start...].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            // A name without a value means true.
            values[String(parts[0]), default: []].append(parts.count > 1 ? String(parts[1]) : "true")
        }
        let remote = values["branch.\(branch).pushremote"]?.last ?? values["remote.pushdefault"]?.last
            ?? values["branch.\(branch).remote"]?.last ?? "origin"
        let advice = "Nothing was pulled or pushed. Push in Terminal, or change that setting."
        if let mirror = values["remote.\(remote).mirror"]?.last, !["false", "no", "off", "0", ""].contains(mirror.lowercased()) {
            return "\(remote) is set up as a mirror, so a push would change every branch there. \(advice)"
        }
        let refspecs = values["remote.\(remote).push"] ?? []
        // A leading + forces the push; any source but this branch pushes something else.
        let sources = ["HEAD", "@", branch, "heads/\(branch)", "refs/heads/\(branch)"]
        // Review servers take HEAD:refs/for/main; any other branch would be changed by mistake.
        let destinations = ["", branch, "refs/heads/\(branch)"] + (values["branch.\(branch).merge"] ?? [])
        if let other = refspecs.first(where: { refspec in
            let parts = refspec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard !refspec.hasPrefix("+"), sources.contains(parts[0]) else { return true }
            return parts.count > 1 && !destinations.contains(parts[1]) && !parts[1].hasPrefix("refs/for/")
        }) {
            return "Git is set up to push \(other) to \(remote), which can change more than this branch. \(advice)"
        }
        if refspecs.isEmpty, values["push.default"]?.last == "matching" {
            return "Git is set up to push every branch with a matching name (push.default). \(advice)"
        }
        return nil
    }

    /// Publishes a new branch. Git also applies remote.origin.push to a branch named on the command
    /// line, and a leading + there would overwrite a branch of the same name on the server.
    private func publish(_ branch: String) async -> CommandResult {
        let config = await runner.run(args: ["config", "-z", "--get-all", "remote.origin.push"], timeout: 15)
        // Git exits with 1 when nothing is configured.
        guard config.succeeded || (config.exitCode == 1 && !config.timedOut) else { return config }
        if config.succeeded, config.truncated || config.stdout.contains("+") {
            return Self.refusal("Git is set up to force pushes to origin (remote.origin.push), which could overwrite a branch with this name there. Nothing was pushed. Push in Terminal, or change that setting.")
        }
        // A branch can follow another repository, such as a fork, without having been fetched from there.
        // Publishing it to origin would put it in the wrong place and replace that link.
        var link: [String: String] = [:]
        for name in ["remote", "merge"] {
            let setting = await runner.run(args: ["config", "--get", "branch.\(branch).\(name)"], timeout: 15)
            guard setting.succeeded || (setting.exitCode == 1 && !setting.timedOut) else { return setting }
            if setting.succeeded { link[name] = Self.lastLine(setting) }
        }
        let ref = "refs/heads/" + branch
        if link["remote", default: "origin"] != "origin" || link["merge", default: ref] != ref {
            return Self.refusal("This branch is already linked to another remote branch, which Git does not track here. Nothing was pushed, because publishing it on origin would put it in the wrong place. Push it in Terminal.")
        }
        // The full name, because Git would read a leading + in a branch name as the order to force the push.
        return await runner.run(args: ["push", "--set-upstream", "origin", ref], timeout: 60)
    }

    /// The answer of a command that prints one line. A shell start file on an SSH host may print text before it.
    private static func lastLine(_ result: CommandResult) -> String {
        result.stdout.split(separator: "\n").last.map(String.init) ?? ""
    }

    /// The checked-out branch with its commit and upstream, read in one command.
    private struct BranchState: Equatable {
        var commit, remote, remoteRef, upstream: String
    }

    /// Returns nil when the branch is not checked out any more or has no usable upstream.
    private func branchState(_ branch: String) async -> BranchState? {
        let result = await runner.run(args: [
            "for-each-ref",
            "--format=%(HEAD)%00%(objectname)%00%(upstream:remotename)%00%(upstream:remoteref)%00%(upstream)",
            "refs/heads/" + branch
        ], timeout: 15)
        guard result.succeeded, !result.truncated else { return nil }
        let fields = Self.lastLine(result).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        // Text without a line break may stand before the mark, which is a space for any other branch.
        guard fields.count == 5, fields[0].hasSuffix("*"), !fields.contains("") else { return nil }
        return BranchState(commit: fields[1], remote: fields[2], remoteRef: fields[3], upstream: fields[4])
    }

    /// Fast-forwards the branch to its upstream, then pushes. Not `git pull`: it overwrites ignored
    /// files and merges into whatever branch is checked out when its download ends.
    private func updateAndPush(_ branch: String) async -> (result: CommandResult, fetched: Date?) {
        guard let start = await branchState(branch) else {
            return (Self.refusal("The branch or its upstream could not be read. Nothing was pulled or pushed. Refresh, then sync again."), nil)
        }
        if let problem = await fetchRefspecs().problem { return (problem, nil) }
        if let problem = await pushProblem(for: branch) { return (Self.refusal(problem), nil) }
        // Naming the branch makes the fetch fail when it no longer exists on the server.
        let fetch = await run(
            ["fetch", "--no-prune", "--no-prune-tags", start.remote, start.remoteRef], newer: "--no-prune-tags")
        guard fetch.succeeded else { return (fetch, nil) }
        let fetched = Date()
        let target = await runner.run(args: ["rev-parse", "--verify", start.upstream + "^{commit}"], timeout: 15)
        guard target.succeeded else { return (target, fetched) }
        let commit = String(Self.lastLine(target).suffix(start.commit.count))
        guard !commit.isEmpty, await branchState(branch) == start else {
            return (Self.refusal("The branch changed while new commits were downloaded, or could not be read again. Nothing was pulled or pushed. Check the branch, then sync again."), fetched)
        }
        let merge = await run(
            ["merge", "--ff-only", "--no-squash", "--no-autostash", "--no-overwrite-ignore", commit], newer: "--no-autostash",
            // Stopping a merge while it writes files leaves them behind and blocks every later one.
            timeout: 1800)
        guard merge.succeeded else {
            let blocked = ["untracked working tree files would be overwritten", "would lose untracked files"]
                .contains { merge.stderr.contains($0) }
            return (blocked ? Self.refusal(merge.failureMessage + "\nNothing was changed or pushed. Git may ignore these files here, so they are not counted as changes. Move or rename them, then sync again.") : merge, fetched)
        }
        let workingTree = await runner.run(args: Self.statusArguments, timeout: 15)
        guard workingTree.succeeded else { return (workingTree, fetched) }
        if workingTree.truncated {
            return (Self.refusal("Status output was truncated after pull. Cannot check for unmerged files. Nothing was pushed."), fetched)
        }
        if GitParser.status(workingTree.stdout).unmergedCount > 0 {
            return (Self.refusal("Pull left unmerged files. Resolve them before syncing. Nothing was pushed."), fetched)
        }
        // The branch either was up to date or ahead, or is now exactly at the upstream commit.
        guard let end = await branchState(branch), [start.commit, commit].contains(end.commit),
              end == BranchState(commit: end.commit, remote: start.remote, remoteRef: start.remoteRef, upstream: start.upstream) else {
            return (Self.refusal("The branch changed during the pull, or could not be read again. Nothing was pushed. The branch checked out now may have been moved forward to \(start.upstream). Check it before you sync again."), fetched)
        }
        return (await runner.run(args: ["push"], timeout: 60), fetched)
    }

    public func sync(lastFetch: Date? = nil) async -> SyncOutcome {
        let before = await snapshot(lastFetch: lastFetch)
        var updatedFetch = lastFetch
        let result: CommandResult
        if before.status.dirtyCountIsLowerBound {
            result = CommandResult(stdout: "", stderr: Self.incompleteStatusMessage + " Nothing was pulled or pushed.", exitCode: -1)
        } else if before.status.unmergedCount > 0 {
            result = CommandResult(stdout: "", stderr: "Resolve unmerged files before syncing. Nothing was pushed.", exitCode: -1)
        } else if !before.status.canSync {
            let reason = before.status.isDetached ? "Cannot sync a detached HEAD."
                : before.status.isUnborn ? "Create a commit before syncing this branch."
                : "Sync needs an upstream or a remote named origin."
            result = CommandResult(stdout: "", stderr: before.status.error ?? reason, exitCode: -1)
        } else if before.status.upstream == nil {
            result = await publish(before.status.branch)
        } else {
            let update = await updateAndPush(before.status.branch)
            result = update.result
            updatedFetch = update.fetched ?? lastFetch
        }
        let after = await snapshot(lastFetch: updatedFetch, operationError: result.succeeded ? nil : result.failureMessage)
        return SyncOutcome(result: result, snapshot: after)
    }
}
