import Foundation

public struct RepoSnapshot: Sendable {
    public var status: RepoStatus
    public var commits: [Commit]
    /// The commit that was checked out when the status was read.
    var head: String?
    /// SSH itself failed, so nothing on the repository's machine was reached.
    var connectionFailure: String?
}

public struct SyncOutcome: Sendable {
    public let result: CommandResult
    public let snapshot: RepoSnapshot
}

public struct RepoService: Sendable {
    let runner: any GitRunner
    // Fetching must be able to finish on a slow connection: a killed fetch starts again from
    // zero and leaves its partial download on disk. Stalled transfers end sooner (GitRunner).
    private static let fetchTimeout: TimeInterval = 600
    // Killing a merge while it writes files leaves them behind and blocks every later Sync.
    private static let syncTimeout: TimeInterval = 1800
    private static let statusArguments = ["status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"]
    private static let incompleteStatusMessage = "There are too many changed files to list, so Git Manager cannot check them for conflicts and Sync is off. Commit them, or add generated files to .gitignore, then refresh."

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
            return RepoSnapshot(status: status, commits: [], connectionFailure: result.exitCode == 255 ? result.failureMessage : nil)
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
            let comparesUpstream = status.upstream != nil && !status.upstreamGone
            let revisions = comparesUpstream ? ["@{u}..HEAD"] : ["-n", String(GitParser.maximumCommits), "HEAD", "--not", "--remotes"]
            let pending = await runner.run(args: ["rev-list"] + revisions + ["--"], timeout: 15)
            if pending.succeeded {
                unpushed = Set(pending.stdout.split(separator: "\n").map(String.init))
            } else {
                errors.append(pending.failureMessage)
            }
        }
        var commits: [Commit] = []
        if !status.isUnborn {
            let log = await runner.run(args: [
                "log", "--no-color", "--no-show-signature", "-n", String(GitParser.maximumCommits),
                "--format=%H%x00%s%x00%an%x00%aI%x00%x1e"
            ], timeout: 15)
            if log.succeeded { commits = GitParser.commits(log.stdout, unpushed: unpushed) }
            else { errors.append(log.failureMessage) }
        }
        status.error = errors.isEmpty ? nil : errors.joined(separator: "\n")
        return RepoSnapshot(status: status, commits: commits, head: Self.head(inStatus: result.stdout))
    }

    /// Runs Git without the options it does not know: hosts can have an older Git. It rejects an
    /// unknown option before it does anything, and lacks the behaviour the option turns off.
    private func run(_ args: [String], newer: [String], timeout: TimeInterval) async -> CommandResult {
        var args = args
        while true {
            let result = await runner.run(args: args, timeout: timeout)
            guard result.exitCode == 129, let unknown = newer.first(where: {
                args.contains($0) && result.stderr.contains("`\($0.dropFirst(2))'")
            }) else { return result }
            args.removeAll { $0 == unknown }
        }
    }

    private func runFetch(_ options: [String], from source: [String] = [], timeout: TimeInterval) async -> CommandResult {
        // Submodules would inherit --prune without any check. FETCH_HEAD belongs to the user's own commands.
        let args = ["fetch"] + options + ["--no-prune-tags", "--no-recurse-submodules", "--no-write-fetch-head"] + source
        let newer = ["--no-prune-tags", "--no-write-fetch-head"]
        let result = await run(args, newer: newer, timeout: timeout)
        if result.exitCode == 255, result.stderr.contains("FETCH_HEAD") {
            // An older Git that may not write the file ends with the code that otherwise means SSH could not connect.
            return CommandResult(stdout: result.stdout, stderr: result.stderr, exitCode: 128)
        }
        // Another worktree of the same repository updated the same tracking branch at the same moment.
        guard !result.succeeded, !result.timedOut,
              result.stderr.contains("cannot lock ref"), result.stderr.contains("but expected") else { return result }
        return await run(args, newer: newer, timeout: timeout)
    }

    private enum Configuration { case values([String: [String]]), failure(CommandResult) }

    /// Reads all settings whose lowercase name matches `pattern`; `names` are the possible starts of a name.
    private func configuration(_ pattern: String, names: [String]) async -> Configuration {
        let result = await runner.run(args: ["config", "-z", "--get-regexp", pattern], timeout: 15)
        // Git exits with 1 when nothing matches. Anything else, such as an unreachable host, ends here.
        guard result.succeeded || (result.exitCode == 1 && !result.timedOut) else { return .failure(result) }
        if result.truncated { return .failure(refusal("The Git configuration is too long to check. Nothing was pulled or pushed.")) }
        var values: [String: [String]] = [:]
        for entry in result.stdout.split(separator: "\0") {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            // Text that a shell start file on an SSH host prints would hide the first setting.
            // Compared as bytes: a branch name that starts with a combining mark merges with the dot before it.
            guard names.contains(where: { name.utf8.starts(with: $0.utf8) }) else {
                return .failure(refusal("The Git configuration could not be read reliably. If this repository is on another computer, a shell start file there may print text. Nothing was pulled or pushed."))
            }
            values[name, default: []].append(parts.count > 1 ? String(parts[1]) : "true")
        }
        return .values(values)
    }

    /// The part of a fetch refspec that names what is written here, if anything is.
    private static func destination(ofFetch refspec: String) -> String? {
        guard !refspec.hasPrefix("^"), let colon = refspec.lastIndex(of: ":") else { return nil }
        let name = String(refspec[refspec.index(after: colon)...])
        if name.isEmpty || name.hasPrefix("refs/") { return name.isEmpty ? nil : name }
        return ["heads/", "tags/", "remotes/"].contains { name.hasPrefix($0) } ? "refs/" + name : "refs/heads/" + name
    }

    /// A forced refspec that writes local branches replaces them on every fetch, with their unpushed commits.
    private static func forcedFetchProblem(_ refspecs: [String]) -> String? {
        let branches = "refs/heads/"
        guard let refspec = refspecs.first(where: { refspec in
            guard refspec.hasPrefix("+"), let name = destination(ofFetch: refspec) else { return false }
            guard let star = name.firstIndex(of: "*") else { return name.hasPrefix(branches) }
            let start = String(name[..<star])
            return start.hasPrefix(branches) || branches.hasPrefix(start)
        }) else { return nil }
        return "Git is set up to overwrite local branches when it fetches (\(refspec)), which can discard commits that were never pushed. Nothing was fetched, pulled or pushed. Change the fetch setting of that remote, or fetch in Terminal."
    }

    public func fetch() async -> CommandResult {
        let values: [String: [String]]
        switch await configuration(#"^remote\..*\.fetch$"#, names: ["remote."]) {
        case .failure(let result): return result
        case .values(let read): values = read
        }
        let refspecs = values.values.flatMap { $0 }
        if let problem = Self.forcedFetchProblem(refspecs) { return refusal(problem) }
        // Prune only remote-tracking branches. A refspec that writes to local branches or
        // tags, or fetch.pruneTags, would make --prune delete ones that were never pushed.
        let onlyTracking = refspecs.allSatisfy { Self.destination(ofFetch: $0)?.hasPrefix("refs/remotes/") ?? $0.hasPrefix("^") }
        return await runFetch([onlyTracking && !refspecs.isEmpty ? "--prune" : "--no-prune"], timeout: Self.fetchTimeout)
    }

    /// What Sync fetches, and where it pushes. All names are exact, so nothing depends on
    /// the branch that happens to be checked out when a command starts.
    private struct SyncRoute {
        enum Push { case to(remote: String, refs: [String]), refuse(String) }
        let remote: String
        let merge: String
        let push: Push
        /// Git checks or pushes something by the name of the branch: a pre-push hook in the settings, or submodules.
        var pushesByName = false
    }
    private enum RoutePlan { case route(SyncRoute), refuse(String) }

    /// True when these merge options choose a strategy or squash, which `--ff-only` does not prevent.
    private static func changesTheMerge(_ options: String) -> Bool {
        options.filter { !"\"'\\".contains($0) }.split(whereSeparator: \.isWhitespace).contains { word in
            if word.hasPrefix("--") {
                let name = word.prefix { $0 != "=" }
                return name == "--strategy" || (name.count > 3 && "--squash".hasPrefix(name))
            }
            // Short options can be joined, as in -ns; the rest of the word belongs to one that takes a value.
            return word.hasPrefix("-") && word.prefix { !"XmFS".contains($0) }.contains("s")
        }
    }

    /// Reads where this branch is pulled from and pushed to. Refuses settings with which Sync could
    /// overwrite local commits, make a merge, or change anything else on the server; and, for a new
    /// branch, settings that say it does not belong on origin under its own name.
    private func route(for branch: String, publishing: Bool = false) async -> RoutePlan {
        let values: [String: [String]]
        switch await configuration(
            #"^(hook\.|(push\.(default|recursesubmodules)|submodule\.recurse|pull\.twohead|remote\.pushdefault|remote\..*\.(push|pushurl|mirror|fetch)|branch\..*\.(remote|pushremote|merge|mergeoptions))$)"#,
            names: ["push.", "submodule.recurse", "hook.", "pull.twohead", "remote.", "branch."]) {
        case .failure(let result): return .refuse(result.failureMessage)
        case .values(let read): values = read
        }
        let own = "refs/heads/\(branch)"
        let source = values["branch.\(branch).remote"]?.last ?? "origin"
        let remote = values["branch.\(branch).pushremote"]?.last ?? values["remote.pushdefault"]?.last ?? source
        let advice = "Nothing was pulled or pushed. Push in Terminal, or change that setting."
        let off = ["false", "no", "off", "0", ""]
        if let mirror = values["remote.\(remote).mirror"]?.last, !off.contains(mirror.lowercased()) {
            return .refuse("\(remote) is set up as a mirror, so a push would change every branch there. \(advice)")
        }
        let refspecs = values["remote.\(remote).push"] ?? []
        // Review servers take HEAD:refs/for/main; any other branch would be changed by mistake.
        let branches = ["", branch, own, "refs/heads/*"] + (publishing ? [] : values["branch.\(branch).merge"] ?? [])
        if let other = refspecs.first(where: { refspec in
            guard let colon = refspec.firstIndex(of: ":") else { return false }
            let destination = String(refspec[refspec.index(after: colon)...])
            return !branches.contains(destination) && (publishing || !destination.hasPrefix("refs/for/"))
        }) {
            return .refuse("Git is set up to push \(other) to \(remote), not to a branch named \(branch). \(advice)")
        }
        if publishing { return .route(SyncRoute(remote: source, merge: own, push: .to(remote: remote, refs: [own]))) }
        // A leading + forces the push; any source but this branch pushes something else.
        let sources = ["HEAD", "@", branch, "heads/\(branch)", own]
        if let other = refspecs.first(where: { !sources.contains(String($0.split(separator: ":", omittingEmptySubsequences: false).first ?? "")) }) {
            return .refuse("Git is set up to push \(other) to \(remote), which can change more than this branch. \(advice)")
        }
        let mode = values["push.default"]?.last ?? "simple"
        if refspecs.isEmpty, mode == "matching" {
            return .refuse("Git is set up to push every branch with a matching name (push.default). \(advice)")
        }
        if let problem = Self.forcedFetchProblem(values["remote.\(source).fetch"] ?? []) { return .refuse(problem) }
        let strategies = (values["pull.twohead"] ?? []).flatMap { $0.split(separator: " ").map(String.init) }
        if strategies.contains(where: { !["ort", "recursive"].contains($0) })
            || (values["branch.\(branch).mergeoptions"] ?? []).contains(where: Self.changesTheMerge) {
            return .refuse("Git is set up to merge with a special strategy or to squash (pull.twohead or branch.\(branch).mergeOptions), and Sync never merges. Nothing was pulled or pushed. Pull in Terminal, or change that setting.")
        }
        guard let merges = values["branch.\(branch).merge"], let merge = merges.last, merges.count == 1 else {
            return .refuse("This branch does not follow exactly one branch. Nothing was pulled or pushed. Pull in Terminal.")
        }

        let push: SyncRoute.Push
        if !refspecs.isEmpty {
            let refs = refspecs.map { refspec -> String in
                let destination = refspec.firstIndex(of: ":").map { String(refspec[refspec.index(after: $0)...]) } ?? ""
                return ["", branch, "refs/heads/*"].contains(destination) ? own : destination
            }
            push = .to(remote: remote, refs: refs)
        } else {
            switch mode {
            case "simple" where remote == source && merge != own:
                push = .refuse("This branch follows \(merge), which has another name, so Git does not push it. Nothing was pushed. Push it once in Terminal.")
            case "simple", "current":
                push = .to(remote: remote, refs: [own])
            case "upstream" where remote == source, "tracking" where remote == source:
                push = .to(remote: remote, refs: [merge])
            default:
                push = .refuse("Git is set up not to push this branch without a destination (push.default is \(mode)). Nothing was pushed. Push in Terminal, or change that setting.")
            }
        }
        // The button says Sync, so it must not create a branch on a server. Only the server knows: a tracking
        // branch can be missing (a remote given as a URL) or left over from a branch that was deleted there.
        if case .to(_, let refs) = push {
            // ls-remote with a name asks the address for fetching, which can be another repository.
            let addresses = values["remote.\(remote).pushurl"] ?? [remote]
            for ref in refs where ref.hasPrefix("refs/heads/") && (remote != source || ref != merge) {
                for address in addresses {
                    let listed = await runner.run(args: ["ls-remote", address, ref], timeout: 60)
                    guard listed.succeeded else { return .refuse(listed.failureMessage + "\nNothing was pulled or pushed.") }
                    guard !listed.truncated, listed.stdout.split(separator: "\n").contains(where: { $0.hasSuffix("\t" + ref) }) else {
                        return .refuse("Sync would create the branch \(ref.dropFirst("refs/heads/".count)) on \(remote). Nothing was pulled or pushed. Push it once in Terminal, then sync.")
                    }
                }
            }
        }
        // Any such value counts, even if a later one overrides it: pushing by name is right without them too.
        let pushesByName = values.contains { name, set in name.utf8.starts(with: "hook.".utf8) && set.contains("pre-push") }
            || (values["push.recursesubmodules"] ?? []).contains { ["on-demand", "only"].contains($0) }
            || (values["submodule.recurse"] ?? []).contains { !off.contains($0.lowercased()) }
        return .route(SyncRoute(remote: source, merge: merge, push: push, pushesByName: pushesByName))
    }

    private enum PublishPlan { case publish, pull, refuse(String) }

    /// Decides how to sync a branch whose upstream Git cannot show. The branch may be new, but it
    /// may also follow a branch that was never fetched, for example in a fork. Publishing that
    /// one to origin would send it to the wrong repository.
    private func publishPlan(for branch: String) async -> PublishPlan {
        var values: [String: String] = [:]
        for key in ["branch.\(branch).remote", "branch.\(branch).merge", "branch.\(branch).pushRemote", "remote.pushDefault"] {
            let result = await runner.run(args: ["config", "--get", key], timeout: 15)
            if result.succeeded {
                values[key] = result.stdout.trimmingCharacters(in: .newlines)
            } else if result.exitCode != 1 || result.timedOut {
                // Git exits with 1 when the setting is absent.
                return .refuse(result.failureMessage)
            }
        }
        let remote = values["branch.\(branch).remote"], merge = values["branch.\(branch).merge"]
        let pushRemote = values["branch.\(branch).pushRemote"] ?? values["remote.pushDefault"]
        if let other = [remote, pushRemote].compactMap({ $0 }).first(where: { $0 != "origin" }) {
            return .refuse("This branch is set up for \(other), not origin. Nothing was pushed. Push it once in Terminal.")
        }
        guard let merge else { return .publish }
        guard merge == "refs/heads/\(branch)" else {
            return .refuse("This branch follows \(merge) on origin, but this repository is not set up to fetch that branch. Nothing was pulled or pushed. Pull and push in Terminal.")
        }
        return .pull
    }

    /// True for the first push to an empty repository: the branch follows origin, which has no branches at all.
    private func originIsEmpty() async -> Bool {
        let heads = await runner.run(args: ["ls-remote", "--heads", "origin"], timeout: 60)
        return heads.succeeded && !heads.truncated && heads.stdout.isEmpty
    }

    /// Git ignores an empty or damaged .git folder and answers for the repository around it, which Sync would
    /// then pull and push. Named with --git-dir, the .git in this folder is the only one Git tries: a folder, a
    /// link, or the file of a worktree or submodule. The exit code alone decides, so a login script's text and
    /// core.worktree, here or in the repository around it, cannot change the answer.
    private func outerRepositoryProblem() async -> String? {
        let own = await runner.run(args: ["--git-dir=.git", "rev-parse", "--git-dir"], timeout: 15)
        guard !own.succeeded else { return nil }
        // Git exits with 128 when .git is missing or no repository; anything else is another failure.
        guard own.exitCode == 128, !own.timedOut else { return own.failureMessage }
        return "This folder is inside another Git repository, and Git uses that one instead. Nothing was pulled or pushed. If this folder should be a repository, its .git folder is empty or damaged. To sync the outer repository, add its top folder."
    }

    private func refusal(_ message: String) -> CommandResult {
        CommandResult(stdout: "", stderr: message, exitCode: -1)
    }

    /// `displayed` is the status the user saw when choosing Sync.
    public func sync(lastFetch: Date? = nil, displayed: RepoStatus? = nil) async -> SyncOutcome {
        let before = await snapshot(lastFetch: lastFetch)
        if before.connectionFailure != nil { // Asking the same host again could only fail once more.
            return SyncOutcome(result: refusal(before.status.error ?? "The host could not be reached."), snapshot: before)
        }
        var updatedFetch = lastFetch
        let result: CommandResult
        if before.status.dirtyCountIsLowerBound {
            result = CommandResult(stdout: "", stderr: Self.incompleteStatusMessage + " Nothing was pulled or pushed.", exitCode: -1)
        } else if before.status.unmergedCount > 0 {
            result = CommandResult(stdout: "", stderr: "Some files have conflicts. Resolve them in your editor, then sync. Nothing was pulled or pushed.", exitCode: -1)
        } else if !before.status.canSync {
            let reason = before.status.isDetached ? "No branch is checked out, so there is nothing to sync."
                : before.status.isUnborn ? "Create a commit before syncing this branch."
                : "This repository has no remote named origin, so there is nowhere to sync to. Add one in Terminal."
            result = refusal(before.status.error ?? reason)
        } else if let displayed, displayed.branch != before.status.branch || displayed.upstream != before.status.upstream {
            result = refusal("The checked out branch, or the remote branch it follows, has changed since the last refresh. Nothing was pulled or pushed. Check the branch, then sync again.")
        } else {
            let branch = before.status.branch
            var plan = PublishPlan.pull
            if let problem = await outerRepositoryProblem() {
                plan = .refuse(problem)
            } else if before.status.upstream == nil {
                plan = await publishPlan(for: branch)
            } else if before.status.upstreamGone, before.status.upstream == "origin/" + branch {
                let configured = await publishPlan(for: branch)
                if case .refuse = configured { plan = configured }
                else if await originIsEmpty() { plan = .publish }
            }
            switch plan {
            case .refuse(let reason): result = refusal(reason)
            case .publish:
                switch await route(for: branch, publishing: true) {
                case .refuse(let reason): result = refusal(reason)
                case .route:
                    // Full names: a branch may share its name with a tag or start with a refspec character such as +.
                    // The empty lease lets the push create the branch, but never change one that is already there.
                    result = await runner.run(
                        args: ["push", "--force-with-lease=refs/heads/\(branch):", "--set-upstream", "origin",
                               "refs/heads/\(branch):refs/heads/\(branch)"], timeout: Self.syncTimeout)
                }
            case .pull:
                switch await route(for: branch) {
                case .refuse(let reason): result = refusal(reason)
                case .route(let route): (result, updatedFetch) = await pullThenPush(before, route)
                }
            }
        }
        let after = await snapshot(lastFetch: updatedFetch, operationError: result.succeeded ? nil : result.failureMessage)
        return SyncOutcome(result: result, snapshot: after)
    }

    /// Whether Git may run a pre-push hook file, also in the folder that core.hooksPath names. Only Git runs on a
    /// host, so Git reads the file. Any answer but a missing file counts as a hook.
    private func mayHavePrePushHook() async -> Bool {
        let path = await runner.run(args: ["rev-parse", "--git-path", "hooks/pre-push"], timeout: 15)
        guard path.succeeded, path.stdout.hasSuffix("\n"), !path.stdout.unicodeScalars.contains("\u{FFFD}") else { return true }
        let hook = await runner.run(args: ["hash-object", "--no-filters", "--", String(path.stdout.dropLast())], timeout: 15)
        return hook.succeeded || hook.timedOut || hook.exitCode != 128
            || !["No such file or directory", "Not a directory"].contains { hook.stderr.contains($0) }
    }

    private static func isCommitID(_ text: String) -> Bool {
        [40, 64].contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func head(inStatus output: String) -> String? {
        let name = "# branch.oid "
        let head = output.split(separator: "\0").first { $0.hasPrefix(name) }.map { String($0.dropFirst(name.count)) }
        return head.flatMap { isCommitID($0) ? $0 : nil }
    }

    private enum StatusCheck { case passed(head: String), failed(CommandResult) }

    /// Reads the status between two steps of a Sync. The user may have switched branches in Terminal meanwhile.
    private func check(_ before: RepoStatus, after step: String, consequence: String) async -> StatusCheck {
        let result = await runner.run(args: Self.statusArguments, timeout: 15)
        guard result.succeeded else { return .failed(result) }
        if result.truncated {
            return .failed(refusal("There are too many changed files to check for conflicts after the \(step). \(consequence)"))
        }
        let status = GitParser.status(result.stdout)
        guard status.branch == before.branch, status.isDetached == before.isDetached, status.upstream == before.upstream else {
            // Git cannot merge only if a branch is still checked out, so a switch in the last moment can move the new one.
            let moved = step == "pull" && status.branch != before.branch && !status.isDetached
                ? " \(status.branch) may have been moved forward to \(before.upstream ?? before.branch)." : ""
            return .failed(refusal("The branch changed during the \(step): the checked out branch, or the remote branch it follows, is not the same any more. \(consequence)\(moved) Check the branch, then sync again."))
        }
        if status.unmergedCount > 0 {
            return .failed(refusal("Some files have conflicts after the \(step). Resolve them in your editor, then sync. \(consequence)"))
        }
        guard let head = Self.head(inStatus: result.stdout) else {
            return .failed(refusal("Git did not report the current commit. If this repository is on another computer, a shell start file there may print text. \(consequence)"))
        }
        return .passed(head: head)
    }

    /// Fetch, check, merge the exact commit, check, push the exact commit. Not `git pull`: it merges into
    /// whatever branch is checked out when its download ends, and overwrites ignored files without asking.
    private func pullThenPush(_ snapshot: RepoSnapshot, _ route: SyncRoute) async -> (CommandResult, Date?) {
        let before = snapshot.status
        var target = ""
        if before.upstream == nil {
            // A single-branch clone has no tracking branch for this one, so ask the server for the commit.
            let listed = await runner.run(args: ["ls-remote", route.remote, route.merge], timeout: 60)
            guard listed.succeeded else { return (listed, before.lastFetch) }
            for line in listed.stdout.split(separator: "\n") where !listed.truncated && line.hasSuffix("\t" + route.merge) {
                target = String(line.prefix { $0 != "\t" })
            }
            guard Self.isCommitID(target) else {
                return (refusal("couldn't find remote ref \(route.merge). Nothing was pulled or pushed."), before.lastFetch)
            }
        }
        // Naming the branch makes this fail when it was deleted on the server; a push would create it again.
        let fetch = await runFetch(["--no-prune"], from: [route.remote, route.merge], timeout: Self.syncTimeout)
        guard fetch.succeeded else { return (fetch, before.lastFetch) }
        let fetched = Date()
        // Read before the check, so that nothing but the start of the merge lies between the two.
        let upstream = before.upstream == nil ? nil
            : await runner.run(args: ["rev-parse", "--verify", "--quiet", "\(before.branch)@{upstream}^{commit}"], timeout: 15)
        switch await check(before, after: "fetch", consequence: "Nothing was pulled or pushed.") {
        case .failed(let result): return (result, fetched)
        case .passed(let head):
            if head != snapshot.head {
                return (refusal("The branch changed during the fetch. Nothing was pulled or pushed. Check the branch, then sync again."), fetched)
            }
        }
        if let upstream {
            target = upstream.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard upstream.succeeded, Self.isCommitID(target) else {
                return (refusal("The upstream commit could not be read. Nothing was pulled or pushed. \(upstream.stderr)"), fetched)
            }
        }
        let merge = await run(["merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", target],
                              newer: ["--no-autostash"], timeout: Self.syncTimeout)
        guard merge.succeeded else { return (merge, fetched) }
        let head: String
        switch await check(before, after: "pull", consequence: "Nothing was pushed.") {
        case .failed(let result): return (result, fetched)
        case .passed(let commit): head = commit
        }
        // Either nothing was pulled, or the branch is now exactly at the fetched commit. Anything else was made
        // meanwhile, for example while a post-merge hook ran.
        guard head == snapshot.head || head == target else {
            return (refusal("The branch changed during the pull. Nothing was pushed. Check the branch, then sync again."), fetched)
        }
        switch route.push {
        // Without own commits there was nothing to push.
        case .refuse(let reason): return (head == target ? merge : refusal(reason), fetched)
        case .to(let remote, let refs):
            var source = head
            var byName = route.pushesByName
            if !byName { byName = await mayHavePrePushHook() }
            if byName {
                // A pre-push hook can hold a branch back by its name, and Git pushes submodules only along with a
                // name. Git reads the branch again then, so this check stands right before the push.
                source = "refs/heads/" + before.branch
                let current = await runner.run(args: ["rev-parse", "--verify", source], timeout: 15)
                guard current.succeeded else { return (current, fetched) }
                guard current.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == head else {
                    return (refusal("The branch changed before the push. Nothing was pushed. Check the branch, then sync again."), fetched)
                }
            }
            return (await runner.run(args: ["push", remote] + refs.map { source + ":" + $0 }, timeout: Self.syncTimeout), fetched)
        }
    }
}
