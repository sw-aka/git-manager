import Foundation

public struct RepoSnapshot: Sendable {
    public var status: RepoStatus
    public var commits: [Commit]
    /// The commit that was checked out when the status was read.
    var head: String?
    /// SSH itself failed, so nothing on the repository's machine was reached.
    var connectionFailure: String?
    /// Submodules that are not at the commit recorded for them.
    var movedSubmodules: Set<String> = []
    /// Submodules in the index that differ from the last commit.
    var stagedSubmodules: [String] = []
}

public struct SyncOutcome: Sendable {
    public let result: CommandResult
    public let snapshot: RepoSnapshot
}

// Git compares names as bytes. Swift finds two encodings of one letter equal, and does not see a prefix that is
// followed by a combining mark.
private func same(_ one: String?, _ other: String?) -> Bool { one.map { Array($0.utf8) } == other.map { Array($0.utf8) } }
private extension String {
    func begins(with prefix: String) -> Bool { utf8.starts(with: prefix.utf8) }
    func removing(prefix: String) -> String { String(decoding: utf8.dropFirst(prefix.utf8.count), as: UTF8.self) }
}

/// Git settings by their exact names.
private struct Settings {
    private var values: [[UInt8]: [String]] = [:]
    subscript(name: String) -> [String]? { values[Array(name.utf8)] }
    mutating func add(_ value: String, to name: String) { values[Array(name.utf8), default: []].append(value) }
    /// The values of `start.NAME.end` for every NAME.
    func all(_ start: String, _ end: String) -> [(name: String, values: [String])] {
        let start = Array((start + ".").utf8), end = Array(("." + end).utf8)
        return values.compactMap { key, set in
            guard key.count >= start.count + end.count, key.starts(with: start), key.suffix(end.count).elementsEqual(end) else { return nil }
            return (String(decoding: key[start.count..<(key.count - end.count)], as: UTF8.self), set)
        }
    }
    func isOff(_ name: String) -> Bool { self[name]?.last.map(Self.isOff) ?? false }
    static func isOff(_ value: String) -> Bool { ["false", "no", "off", "0", ""].contains(value.lowercased()) }
}

private struct Refspec {
    let text: String, source: String, destination: String?
    let isForced: Bool, isNegative: Bool

    init(_ text: String) {
        self.text = text
        isForced = text.begins(with: "+")
        isNegative = text.begins(with: "^")
        let body = text.utf8.dropFirst(isForced || isNegative ? 1 : 0)
        let colon = body.lastIndex(of: UInt8(ascii: ":"))
        source = String(decoding: body[..<(colon ?? body.endIndex)], as: UTF8.self)
        destination = colon.map { String(decoding: body[body.index(after: $0)...], as: UTF8.self) }
    }
    /// The full name of what a fetch writes here, if anything.
    var written: String? {
        guard !isNegative, let name = destination, !name.isEmpty else { return nil }
        if name.begins(with: "refs/") { return name }
        return ["heads/", "tags/", "remotes/"].contains { name.begins(with: $0) } ? "refs/" + name : "refs/heads/" + name
    }
    var writesTrackingBranches: Bool { written?.begins(with: "refs/remotes/") ?? false }
}

public struct RepoService: Sendable {
    let runner: any GitRunner
    // Fetching must be able to finish on a slow connection: a killed fetch starts again from
    // zero and leaves its partial download on disk. Stalled transfers end sooner (GitRunner).
    private static let fetchTimeout: TimeInterval = 600
    // Killing a merge while it writes files leaves them behind and blocks every later Sync.
    private static let syncTimeout: TimeInterval = 1800
    private static let statusArguments = ["status", "--porcelain=v2", "--branch", "--untracked-files=all", findRenames, "-z"]
    // Comparing contents to find renamed files that were also edited would download them in a partial clone.
    private static let findRenames = "--find-renames=100%"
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

    private func runStatus() async -> CommandResult {
        await run(Self.statusArguments, newer: [Self.findRenames], timeout: 15)
    }

    public func snapshot(lastFetch: Date? = nil, operationError: String? = nil) async -> RepoSnapshot {
        let result = await runStatus()
        guard result.succeeded else {
            var status = RepoStatus()
            status.lastFetch = lastFetch
            status.error = [operationError, result.failureMessage].compactMap { $0 }.joined(separator: "\n")
            return RepoSnapshot(status: status, commits: [], connectionFailure: result.exitCode == 255 ? result.failureMessage : nil)
        }
        var status = GitParser.status(result.stdout, truncated: result.truncated)
        status.lastFetch = lastFetch
        var errors = [operationError, status.error].compactMap { $0 }
        if result.truncated { errors.append(Self.incompleteStatusMessage) }
        // With --git-dir, this fails where Git would answer for the repository around a damaged one.
        var remotes = await runner.run(args: ["--git-dir=.git", "remote"], timeout: 15)
        if remotes.exitCode == 128, !remotes.timedOut, remotes.stderr.contains("not a git repository") {
            switch await outerRepository() {
            case .damaged:
                status = RepoStatus()
                status.lastFetch = lastFetch
                // The fetch before this may have failed for the same reason.
                let isKnown = operationError?.begins(with: Self.damagedMessage) ?? false
                status.error = isKnown ? operationError : [operationError, Self.damagedMessage].compactMap { $0 }.joined(separator: "\n")
                return RepoSnapshot(status: status, commits: [])
            case .failure(let result): remotes = result
            case .subfolder: remotes = await runner.run(args: ["remote"], timeout: 15)
            }
        }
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
        return RepoSnapshot(status: status, commits: commits, head: Self.head(inStatus: result.stdout),
                            movedSubmodules: Self.movedSubmodules(inStatus: result.stdout),
                            stagedSubmodules: Self.stagedSubmodules(inStatus: result.stdout))
    }

    /// The whole subject of a commit whose list entry was cut off, or nil when that entry is complete.
    public func cutOffSubject(of commit: Commit) async -> String? {
        commit.subject.unicodeScalars.count > GitParser.maximumTextLength ? await subject(of: commit.hash) : nil
    }

    /// The whole subject of a commit. The list keeps only its beginning.
    func subject(of commit: String) async -> String? {
        guard Self.isCommitID(commit) else { return nil }
        let log = await runner.run(args: ["log", "--no-color", "--no-show-signature", "-n", "1", "--format=%s", commit, "--"], timeout: 15)
        return log.succeeded && !log.truncated && log.stdout.utf8.last == UInt8(ascii: "\n") ? String(log.stdout.dropLast()) : nil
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

    private enum Configuration { case values(Settings), failure(CommandResult) }

    /// Reads all settings whose lowercase name matches `pattern`; `names` are the possible starts of a name.
    /// Write `[.]` for a dot: no quoting of a backslash works in every login shell (see `SSHGitRunner.quote`).
    private func configuration(_ pattern: String, names: [String], of gitDirectory: [String] = []) async -> Configuration {
        let result = await runner.run(args: gitDirectory + ["config", "-z", "--get-regexp", pattern], timeout: 15)
        // Git exits with 1 when nothing matches. Anything else, such as an unreachable host, ends here.
        guard result.succeeded || (result.exitCode == 1 && !result.timedOut) else { return .failure(result) }
        if result.truncated { return .failure(refusal("The Git configuration is too long to check. Nothing was pulled or pushed.")) }
        var values = Settings()
        for entry in result.stdout.split(separator: "\0") {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            // Text that a shell start file on an SSH host prints would hide the first setting.
            // Compared as bytes: a branch name that starts with a combining mark merges with the dot before it.
            guard names.contains(where: { name.begins(with: $0) }) else {
                return .failure(refusal("The Git configuration could not be read reliably. If this repository is on another computer, a shell start file there may print text. Nothing was pulled or pushed."))
            }
            values.add(parts.count > 1 ? String(parts[1]) : "true", to: name)
        }
        return .values(values)
    }

    /// A forced refspec that writes local branches replaces them on every fetch, with their unpushed commits.
    private static func forcedFetchProblem(_ refspecs: [Refspec]) -> String? {
        let branches = "refs/heads/"
        guard let refspec = refspecs.first(where: { refspec in
            guard refspec.isForced, let name = refspec.written else { return false }
            let start = name.utf8.prefix { $0 != UInt8(ascii: "*") }
            return start.starts(with: branches.utf8) || (start.count < name.utf8.count && branches.utf8.starts(with: start))
        }) else { return nil }
        return "Git is set up to overwrite local branches when it fetches (\(refspec.text)), which can discard commits that were never pushed. Nothing was fetched, pulled or pushed. Change the fetch setting of that remote, or fetch in Terminal."
    }

    /// For a remote without an address in the settings, Git may read an old file in .git/remotes or .git/branches.
    /// The settings do not show how that file writes local branches. Git gives the name back if there is no file.
    private func oldRemoteProblem(_ remote: String, in settings: Settings) async -> CommandResult? {
        guard settings["remote.\(remote).url"] == nil, !["", ".", ".."].contains(remote), !remote.utf8.contains(UInt8(ascii: "/")) else { return nil }
        let address = await runner.run(args: ["ls-remote", "--get-url", "--", remote], timeout: 15)
        guard address.succeeded else { return address }
        guard !address.stdout.isEmpty, !same(address.stdout, remote + "\n") else { return nil }
        return refusal("The remote \(remote) is described in an old file in .git/remotes or .git/branches, which Git Manager cannot check. Nothing was fetched, pulled or pushed. Run git remote rename \(remote) \(remote) in Terminal to move it to the settings, then refresh.")
    }

    public func fetch() async -> CommandResult {
        // Names that are not UTF-8 stop a longer pattern in some character sets.
        let sections = ["remote", "branch", "fetch"], pattern = "^(remote|branch|fetch)"
        var settings: Settings
        switch await configuration(pattern, names: sections, of: ["--git-dir=.git"]) {
        case .failure(let result): return result
        case .values(let read): settings = read
        }
        func remotesWithoutAddress() -> Set<[UInt8]> {
            let names = ["origin"] + settings.all("branch", "remote").compactMap(\.values.last) + settings.all("remote", "fetch").map(\.name)
            return Set(names.filter { settings["remote.\($0).url"] == nil }.map { Array($0.utf8) })
        }
        if remotesWithoutAddress().contains(Array("origin".utf8)) {
            // It is also missing when this folder has no repository of its own: then Git reads no settings at all here.
            let own = await runner.run(args: ["--git-dir=.git", "rev-parse", "--git-dir"], timeout: 15)
            if !own.succeeded {
                guard own.exitCode == 128, !own.timedOut else { return own }
                switch await outerRepository() {
                case .damaged: return refusal(Self.damagedMessage + " Nothing was fetched.")
                case .failure(let result): return result
                case .subfolder:
                    switch await configuration(pattern, names: sections) {
                    case .failure(let result): return result
                    case .values(let read): settings = read
                    }
                }
            }
        }
        for remote in remotesWithoutAddress() {
            if let problem = await oldRemoteProblem(String(decoding: remote, as: UTF8.self), in: settings) { return problem }
        }
        let refspecs = settings.all("remote", "fetch").flatMap(\.values).map(Refspec.init)
        if let problem = Self.forcedFetchProblem(refspecs) { return refusal(problem) }
        // Prune only remote-tracking branches. A refspec that writes to local branches or
        // tags, or fetch.pruneTags, would make --prune delete ones that were never pushed.
        guard !refspecs.isEmpty, refspecs.allSatisfy({ $0.isNegative || $0.writesTrackingBranches }) else {
            let result = await runFetch(["--no-prune"], timeout: Self.fetchTimeout)
            return result.succeeded ? await pruneTrackingBranches(settings) ?? result : result
        }
        // Where the user switched pruning off, Git's own rules decide, separately for each remote.
        let keepsBranches = settings.isOff("fetch.prune") || settings.all("remote", "prune").contains { $0.values.last.map(Settings.isOff) ?? false }
        return await runFetch(keepsBranches ? [] : ["--prune"], timeout: Self.fetchTimeout)
    }

    /// Forgets branches deleted on the server when another refspec forbids --prune in the fetch itself, so that the
    /// branch checked out here does not look up to date for ever. Needs a second connection.
    private func pruneTrackingBranches(_ settings: Settings) async -> CommandResult? {
        let head = await runner.run(args: ["symbolic-ref", "--quiet", "HEAD"], timeout: 15)
        let branch = head.stdout.trimmingCharacters(in: .newlines).removing(prefix: "refs/heads/")
        let remote = settings["branch.\(branch).remote"]?.last ?? "origin"
        let refspecs = (settings["remote.\(remote).fetch"] ?? []).map(Refspec.init).filter { $0.isNegative || $0.writesTrackingBranches }
        guard refspecs.contains(where: \.writesTrackingBranches),
              !settings.isOff(settings["remote.\(remote).prune"] == nil ? "fetch.prune" : "remote.\(remote).prune") else { return nil }
        // An empty --refmap and named refspecs: nothing else is written or pruned.
        return await runFetch(["--prune", "--no-tags", "--refmap="], from: ["--", remote] + refspecs.map(\.text), timeout: Self.fetchTimeout)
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
        /// A push would only send the branch back to where it was just fetched from.
        var pushesOnlyToUpstream = false
        /// `git pull` would also check out the new commits of submodules.
        var updatesSubmodules = false
        /// `Lib` and `lib` are the same file on the repository's disk.
        var ignoresCase = false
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
        let values: Settings
        // "hook" without the dot: the match would fail at a hook name that starts with a byte that is not UTF-8.
        switch await configuration(
            "^(hook|(core[.]ignorecase|push[.](default|recursesubmodules|followtags)|submodule[.]recurse|pull[.]twohead|remote[.]pushdefault|remote[.].*[.](push|pushurl|url|mirror|fetch)|url[.].*[.]pushinsteadof|branch[.].*[.](remote|pushremote|merge|mergeoptions))$)",
            names: ["core.ignorecase", "push.", "submodule.recurse", "hook", "pull.twohead", "remote.", "url.", "branch."]) {
        case .failure(let result): return .refuse(result.failureMessage)
        case .values(let read): values = read
        }
        let own = "refs/heads/\(branch)"
        let source = values["branch.\(branch).remote"]?.last ?? "origin"
        let remote = values["branch.\(branch).pushremote"]?.last ?? values["remote.pushdefault"]?.last ?? source
        let advice = "Nothing was pulled or pushed. Push in Terminal, or change that setting."
        if let mirror = values["remote.\(remote).mirror"]?.last, !Settings.isOff(mirror) {
            return .refuse("\(remote) is set up as a mirror, so a push would change every branch there. \(advice)")
        }
        let refspecs = (values["remote.\(remote).push"] ?? []).map(Refspec.init)
        // Review servers take HEAD:refs/for/main; any other branch would be changed by mistake.
        let branches = ["", branch, own, "refs/heads/*"] + (publishing ? [] : values["branch.\(branch).merge"] ?? [])
        if let other = refspecs.first(where: { refspec in
            guard let destination = refspec.destination else { return false }
            return !branches.contains { same($0, destination) } && (publishing || !destination.begins(with: "refs/for/"))
        }) {
            return .refuse("Git is set up to push \(other.text) to \(remote), not to a branch named \(branch). \(advice)")
        }
        if publishing { return .route(SyncRoute(remote: source, merge: own, push: .to(remote: remote, refs: [own]))) }
        // Any source but this branch pushes something else.
        let sources = ["HEAD", "@", branch, "heads/\(branch)", own]
        if let other = refspecs.first(where: { refspec in refspec.isNegative || !sources.contains { same($0, refspec.source) } }) {
            return .refuse("Git is set up to push \(other.text) to \(remote), which can change more than this branch. \(advice)")
        }
        if let forced = refspecs.first(where: \.isForced) {
            return .refuse("Git is set up to force the push (\(forced.text)) to \(remote), which can overwrite newer commits there. \(advice)")
        }
        let mode = values["push.default"]?.last ?? "simple"
        if refspecs.isEmpty, mode == "matching" {
            return .refuse("Git is set up to push every branch with a matching name (push.default). \(advice)")
        }
        if let problem = Self.forcedFetchProblem((values["remote.\(source).fetch"] ?? []).map(Refspec.init)) { return .refuse(problem) }
        if let problem = await oldRemoteProblem(source, in: values) { return .refuse(problem.failureMessage) }
        let strategies = (values["pull.twohead"] ?? []).flatMap { $0.split(separator: " ").map(String.init) }
        if strategies.contains(where: { !["ort", "recursive"].contains($0) })
            || (values["branch.\(branch).mergeoptions"] ?? []).contains(where: Self.changesTheMerge) {
            return .refuse("Git is set up to merge with a special strategy or to squash (pull.twohead or branch.\(branch).mergeOptions), and Sync never merges. Nothing was pulled or pushed. Pull in Terminal, or change that setting.")
        }
        guard let merges = values["branch.\(branch).merge"], let merge = merges.last, merges.count == 1 else {
            return .refuse("This branch does not follow exactly one branch. Nothing was pulled or pushed. Pull in Terminal.")
        }

        var push: SyncRoute.Push
        if !refspecs.isEmpty {
            let refs = refspecs.map { refspec -> String in
                let destination = refspec.destination ?? ""
                return ["", branch, "refs/heads/*"].contains { same($0, destination) } ? own : destination
            }
            push = .to(remote: remote, refs: refs)
        } else {
            switch mode {
            case "simple" where same(remote, source) && !same(merge, own):
                push = .refuse("This branch follows \(merge), which has another name, so Git does not push it. Nothing was pushed. Push it once in Terminal.")
            case "simple", "current":
                push = .to(remote: remote, refs: [own])
            case "upstream" where same(remote, source), "tracking" where same(remote, source):
                push = .to(remote: remote, refs: [merge])
            default:
                push = .refuse("Git is set up not to push this branch without a destination (push.default is \(mode)). Nothing was pushed. Push in Terminal, or change that setting.")
            }
        }
        // The button says Sync, so it must not create a branch on a server. Only the server knows: a tracking
        // branch can be missing (a remote given as a URL) or left over from a branch that was deleted there.
        var pushesOnlyToUpstream = false
        if case .to(_, let refs) = push {
            // ls-remote with a name asks the address for fetching, which can be another repository.
            var addresses = [remote]
            let urls = values["remote.\(remote).url"] ?? [], pushURLs = values["remote.\(remote).pushurl"]
            let isRewritten = !values.all("url", "pushinsteadof").isEmpty
            var pushesElsewhere = isRewritten || urls.count > 1 || pushURLs != nil
            if pushesElsewhere, !urls.isEmpty || pushURLs != nil {
                let listed = await runner.run(args: ["remote", "get-url", "--push", "--all", "--", remote], timeout: 15)
                guard listed.succeeded, !listed.truncated else { return .refuse(listed.failureMessage + "\nNothing was pulled or pushed.") }
                addresses = listed.stdout.split(separator: "\n").map(String.init)
                pushesElsewhere = addresses.count != 1 || !same(addresses.first, urls.first)
                if !pushesElsewhere { addresses = [remote] }
            }
            check: for ref in refs where ref.begins(with: "refs/heads/") {
                // Many block pushes with an address that does not exist. Such a branch is still pulled.
                let isOwnUpstream = same(remote, source) && same(ref, merge)
                for address in addresses {
                    // The fetch of this Sync fails if the branch is missing where it comes from.
                    if isOwnUpstream, !pushesElsewhere || same(address, urls.first) { continue }
                    let listed = await runner.run(args: ["ls-remote", "--", address, ref], timeout: 60)
                    guard listed.succeeded else {
                        if isOwnUpstream { push = .refuse(listed.failureMessage + "\nNothing was pushed."); break check }
                        return .refuse(listed.failureMessage + "\nNothing was pulled or pushed.")
                    }
                    guard !listed.truncated, Self.commit(of: ref, in: listed) != nil else {
                        let problem = "Sync would create the branch \(ref.removing(prefix: "refs/heads/")) on \(remote)."
                        if isOwnUpstream { push = .refuse("\(problem) Nothing was pushed. Push it once in Terminal, then sync."); break check }
                        return .refuse("\(problem) Nothing was pulled or pushed. Push it once in Terminal, then sync.")
                    }
                }
            }
            // A push also sends tags when the user set push.followTags.
            pushesOnlyToUpstream = !pushesElsewhere && same(remote, source) && refs.allSatisfy { same($0, merge) }
                && (values["push.followtags"] == nil || values.isOff("push.followtags"))
        }
        // Any such value counts, even if a later one overrides it: pushing by name is right without them too.
        let recurses = (values["submodule.recurse"] ?? []).contains { !Settings.isOff($0) }
        let hooks = values.all("hook", "event").flatMap(\.values) + (values["hook.event"] ?? [])
        let sendsSubmodules = (values["push.recursesubmodules"] ?? []).contains { ["on-demand", "only"].contains($0) }
        let pushesByName = recurses || sendsSubmodules || hooks.contains("pre-push")
        return .route(SyncRoute(remote: source, merge: merge, push: push, pushesByName: pushesByName,
                                pushesOnlyToUpstream: pushesOnlyToUpstream, updatesSubmodules: recurses,
                                ignoresCase: values["core.ignorecase"] != nil && !values.isOff("core.ignorecase")))
    }

    /// The commit that `ls-remote` lists for exactly this name.
    private static func commit(of ref: String, in listed: CommandResult) -> String? {
        for line in listed.stdout.split(separator: "\n") {
            let words = line.split(separator: "\t", maxSplits: 1)
            if words.count == 2, same(String(words[1]), ref) { return String(words[0]) }
        }
        return nil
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
        guard same(merge, "refs/heads/\(branch)") else {
            if remote == nil {
                return .refuse("This branch is set up to follow \(merge), but the setting that names its remote is missing (branch.\(branch).remote). Nothing was pulled or pushed. Choose the branch to follow with git branch -u in Terminal, then sync.")
            }
            return .refuse("This branch follows \(merge) on origin, but this repository is not set up to fetch that branch. Nothing was pulled or pushed. Pull and push in Terminal.")
        }
        return .pull
    }

    /// True for the first push to an empty repository: the branch follows origin, which has no branches at all.
    private func originIsEmpty() async -> Bool {
        let heads = await runner.run(args: ["ls-remote", "--heads", "origin"], timeout: 60)
        return heads.succeeded && !heads.truncated && heads.stdout.isEmpty
    }

    private static let damagedMessage = "This folder is inside another Git repository, and Git uses that one instead, because the .git folder here is empty or damaged. Look at it in Terminal before you change anything."
    private enum OuterRepository { case damaged, subfolder, failure(CommandResult) }

    /// Why Git finds no repository in this folder: its .git is damaged, or it has none and is part of a repository.
    private func outerRepository() async -> OuterRepository {
        let git = await open(".git")
        if Self.isMissing(git) { return .subfolder }
        return git.succeeded || (git.exitCode == 128 && !git.timedOut) ? .damaged : .failure(git)
    }

    /// Only Git runs on a host, so Git opens the file.
    private func open(_ path: String) async -> CommandResult {
        await runner.run(args: ["hash-object", "--no-filters", "--", path], timeout: 15)
    }
    private static func isMissing(_ opened: CommandResult) -> Bool {
        opened.exitCode == 128 && !opened.timedOut && ["No such file or directory", "Not a directory"].contains { opened.stderr.contains($0) }
    }

    /// Reasons not to sync that the status does not show.
    ///
    /// Git ignores an empty or damaged .git folder and answers for the repository around it, which Sync would
    /// then pull and push. Named with --git-dir, the .git in this folder is the only one Git tries: a folder, a
    /// link, or the file of a worktree or submodule. The exit code alone decides, so a login script's text and
    /// core.worktree, here or in the repository around it, cannot change the answer.
    ///
    /// Between two steps of a series of patches, reverts or cherry-picks the branch looks finished, but holds a part.
    private func hiddenProblem() async -> String? {
        let series = ["rebase-apply/applying", "sequencer/todo"]
        let own = await runner.run(args: ["--git-dir=.git", "rev-parse", "--git-dir"] + series.flatMap { ["--git-path", $0] }, timeout: 15)
        guard own.succeeded else {
            // Git exits with 128 when .git is missing or no repository; anything else is another failure.
            guard own.exitCode == 128, !own.timedOut else { return own.failureMessage }
            return "This folder is inside another Git repository, and Git uses that one instead. Nothing was pulled or pushed. If this folder should be a repository, its .git folder is empty or damaged. To sync the outer repository, add its top folder."
        }
        for path in own.stdout.split(separator: "\n").map(String.init) where series.contains(where: { path.hasSuffix($0) }) {
            let opened = await open(path)
            if opened.succeeded {
                return "A series of patches, reverts or cherry-picks (git am, git revert or git cherry-pick) is not finished. Nothing was pulled or pushed. Finish it in Terminal with --continue, or end it with --quit, which keeps the commits made so far, then sync."
            }
            guard Self.isMissing(opened) else { return opened.failureMessage + "\nNothing was pulled or pushed." }
        }
        return nil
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
        var updatedFetch = lastFetch, updatesSubmodules = false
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
        } else if let displayed, !same(displayed.branch, before.status.branch) || !same(displayed.upstream, before.status.upstream) {
            result = refusal("The checked out branch, or the remote branch it follows, has changed since the last refresh. Nothing was pulled or pushed. Check the branch, then sync again.")
        } else {
            let branch = before.status.branch
            var plan = PublishPlan.pull
            if let problem = await hiddenProblem() {
                plan = .refuse(problem)
            } else if before.status.upstream == nil {
                plan = await publishPlan(for: branch)
            } else if before.status.upstreamGone, same(before.status.upstream, "origin/" + branch) {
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
                        args: ["push", "--force-with-lease=refs/heads/\(branch):", "--set-upstream", "--", "origin",
                               "refs/heads/\(branch):refs/heads/\(branch)"], timeout: Self.syncTimeout)
                }
            case .pull:
                switch await route(for: branch) {
                case .refuse(let reason): result = refusal(reason)
                case .route(let route):
                    updatesSubmodules = route.updatesSubmodules
                    (result, updatedFetch) = await pullThenPush(before, route)
                }
            }
        }
        var after = await snapshot(lastFetch: updatedFetch, operationError: result.succeeded ? nil : result.failureMessage)
        // Never done here: it would move what is checked out in the submodule and overwrite ignored files there.
        if updatesSubmodules, after.head != before.head, !after.movedSubmodules.isSubset(of: before.movedSubmodules) {
            after.status.error = [after.status.error, "The incoming commits moved a submodule, and Sync does not update submodules. Run git submodule update in Terminal."]
                .compactMap { $0 }.joined(separator: "\n")
        }
        return SyncOutcome(result: result, snapshot: after)
    }

    /// Whether Git may run a pre-push hook file, also in the folder that core.hooksPath names. Only Git runs on a
    /// host. Any answer but a missing file counts as a hook.
    private func mayHavePrePushHook() async -> Bool {
        let path = await runner.run(args: ["rev-parse", "--git-path", "hooks/pre-push"], timeout: 15)
        guard path.succeeded, path.stdout.hasSuffix("\n"), !path.stdout.unicodeScalars.contains("\u{FFFD}") else { return true }
        return !Self.isMissing(await open(String(path.stdout.dropLast())))
    }

    private static func isCommitID(_ text: String) -> Bool {
        [40, 64].contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func head(inStatus output: String) -> String? {
        let name = "# branch.oid "
        let head = output.split(separator: "\0").first { $0.hasPrefix(name) }.map { String($0.dropFirst(name.count)) }
        return head.flatMap { isCommitID($0) ? $0 : nil }
    }

    /// `1 .M SC..` and the path after five more words: another commit is checked out than the one recorded.
    private static func movedSubmodules(inStatus output: String) -> Set<String> {
        Set(output.split(separator: "\0").compactMap { record in
            let words = record.split(separator: " ", maxSplits: 8)
            return words.count == 9 && words[0] == "1" && words[2].hasPrefix("SC") ? String(words[8]) : nil
        })
    }

    /// `1 A. S... 000000 160000` and the path after four more words. A moved one starts with 2 and has one word more.
    private static func stagedSubmodules(inStatus output: String) -> [String] {
        output.split(separator: "\0").compactMap { record in
            let before = record.hasPrefix("1 ") ? 8 : record.hasPrefix("2 ") ? 9 : 0
            let words = record.split(separator: " ", maxSplits: before)
            return before > 0 && words.count == before + 1 && !words[1].hasPrefix(".") && words[4] == submoduleMode ? String(words[before]) : nil
        }
    }

    private enum StatusCheck { case passed(head: String), failed(CommandResult) }

    /// Reads the status between two steps of a Sync. The user may have switched branches in Terminal meanwhile.
    private func check(_ before: RepoStatus, after step: String, consequence: String) async -> StatusCheck {
        let result = await runStatus()
        guard result.succeeded else { return .failed(result) }
        if result.truncated {
            return .failed(refusal("There are too many changed files to check for conflicts after the \(step). \(consequence)"))
        }
        let status = GitParser.status(result.stdout)
        guard same(status.branch, before.branch), status.isDetached == before.isDetached, same(status.upstream, before.upstream) else {
            // Git cannot merge only if a branch is still checked out, so a switch in the last moment can move the new one.
            let moved = step == "pull" && !same(status.branch, before.branch) && !status.isDetached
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

    private static let submoduleMode = "160000"

    /// Modes and paths of the raw output of `diff-tree -z`: `:old new commit commit A`, then the path.
    private static func changes(in output: String) -> [(old: Substring, new: Substring, path: String)] {
        let parts = output.split(separator: "\0")
        return stride(from: 0, to: parts.count - 1, by: 2).compactMap { index in
            let words = parts[index].dropFirst().split(separator: " ")
            return words.count < 2 ? nil : (words[0], words[1], String(parts[index + 1]))
        }
    }

    /// Git deletes the whole folder of a submodule, with everything in it that was never committed or pushed, when a
    /// file or link takes the place of the submodule or of a folder above it. No option of `git merge` prevents that.
    /// On a disk that ignores case, a new file `lib` also does this to a submodule `Lib` that stays.
    private func submoduleProblem(_ snapshot: RepoSnapshot, from head: String, to target: String, ignoresCase: Bool) async -> CommandResult? {
        func changes(_ kinds: String) async -> CommandResult {
            // The user's settings could leave submodules out.
            await runner.run(args: ["diff-tree", "-r", "-z", "--raw", "--abbrev=4", "--no-renames", "--ignore-submodules=none",
                                    "--diff-filter=" + kinds, head, target], timeout: 60)
        }
        // Names that differ only in case or encoding can be the same file.
        func folded(_ path: String) -> [UInt8] { Array(path.decomposedStringWithCanonicalMapping.lowercased().utf8) }
        func files(_ changes: [(old: Substring, new: Substring, path: String)]) -> Set<[UInt8]> {
            Set(changes.filter { $0.old == "000000" && $0.new != Self.submoduleMode }.map { folded($0.path) })
        }
        func isReplaced(_ submodule: String, by files: Set<[UInt8]>) -> Bool {
            let path = folded(submodule)
            return files.contains(path) || path.indices.contains { path[$0] == UInt8(ascii: "/") && files.contains(Array(path[..<$0])) }
        }
        let tooMany = "There are too many incoming changes to check whether they replace a submodule. Nothing was pulled or pushed. Pull in Terminal."
        let first = await changes(ignoresCase ? "ADT" : "DT")
        guard first.succeeded else { return first }
        guard !first.truncated else { return refusal(tooMany) }
        let changed = Self.changes(in: first.stdout)
        let lost = changed.filter { $0.old == Self.submoduleMode }
        var added = files(changed), replaced = lost.first { $0.new != "000000" }?.path
        if replaced == nil, !(lost.isEmpty && snapshot.stagedSubmodules.isEmpty), !ignoresCase {
            let result = await changes("A")
            guard result.succeeded else { return result }
            guard !result.truncated else { return refusal(tooMany) }
            added = files(Self.changes(in: result.stdout))
        }
        if replaced == nil { replaced = (lost.map(\.path) + snapshot.stagedSubmodules).first { isReplaced($0, by: added) } }
        if replaced == nil, ignoresCase, !added.isEmpty {
            // Lists only folders and submodules, also those that .gitmodules does not name.
            let tree = await runner.run(args: ["ls-tree", "-r", "-d", "-z", "--abbrev=4", head], timeout: 60)
            guard tree.succeeded else { return tree }
            guard !tree.truncated else { return refusal(tooMany) }
            // `160000 commit abcd`, a tab and the path. A renamed submodule is no file and is not in `added`.
            replaced = tree.stdout.split(separator: "\0").lazy.filter { $0.hasPrefix(Self.submoduleMode + " ") }
                .compactMap { $0.split(separator: "\t", maxSplits: 1).last.map(String.init) }.first { isReplaced($0, by: added) }
        }
        guard let replaced else { return nil }
        // With own commits, the difference also shows these backwards, and the merge changes no files.
        let isBehind = await runner.run(args: ["merge-base", "--is-ancestor", head, target], timeout: 60)
        if isBehind.exitCode == 1, !isBehind.timedOut { return nil }
        guard isBehind.succeeded else { return isBehind }
        return refusal("The incoming commits replace the submodule \(replaced) with a file, which would delete its folder. Nothing was pulled or pushed. Save what you need from it, then pull in Terminal.")
    }

    /// Fetch, check, merge the exact commit, check, push the exact commit. Not `git pull`: it merges into
    /// whatever branch is checked out when its download ends, and overwrites ignored files without asking.
    private func pullThenPush(_ snapshot: RepoSnapshot, _ route: SyncRoute) async -> (CommandResult, Date?) {
        let before = snapshot.status
        var target = ""
        if before.upstream == nil {
            // A single-branch clone has no tracking branch for this one, so ask the server for the commit.
            let listed = await runner.run(args: ["ls-remote", "--", route.remote, route.merge], timeout: 60)
            guard listed.succeeded else { return (listed, before.lastFetch) }
            if !listed.truncated { target = Self.commit(of: route.merge, in: listed) ?? "" }
            guard Self.isCommitID(target) else {
                return (refusal("couldn't find remote ref \(route.merge). Nothing was pulled or pushed."), before.lastFetch)
            }
        }
        // Naming the branch makes this fail when it was deleted on the server; a push would create it again.
        let fetch = await runFetch(["--no-prune"], from: ["--", route.remote, route.merge], timeout: Self.syncTimeout)
        guard fetch.succeeded else { return (fetch, before.lastFetch) }
        let fetched = Date()
        // All this is read before the check, so that nothing but the start of the merge lies between the two.
        let upstream = before.upstream == nil ? nil
            : await runner.run(args: ["rev-parse", "--verify", "--quiet", "\(before.branch)@{upstream}^{commit}"], timeout: 15)
        if let upstream { target = upstream.succeeded ? upstream.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
        var problem: CommandResult?
        if let head = snapshot.head, head != target, Self.isCommitID(target) {
            problem = await submoduleProblem(snapshot, from: head, to: target, ignoresCase: route.ignoresCase)
        }
        switch await check(before, after: "fetch", consequence: "Nothing was pulled or pushed.") {
        case .failed(let result): return (result, fetched)
        case .passed(let head):
            if head != snapshot.head {
                return (refusal("The branch changed during the fetch. Nothing was pulled or pushed. Check the branch, then sync again."), fetched)
            }
        }
        guard Self.isCommitID(target) else {
            return (refusal("The upstream commit could not be read. Nothing was pulled or pushed. \(upstream?.stderr ?? "")"), fetched)
        }
        if let problem { return (problem, fetched) }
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
        // The same without the right to push: a clone of somebody else's project is only pulled.
        case .to where head == target && route.pushesOnlyToUpstream: return (merge, fetched)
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
            return (await runner.run(args: ["push", "--", remote] + refs.map { source + ":" + $0 }, timeout: Self.syncTimeout), fetched)
        }
    }
}
