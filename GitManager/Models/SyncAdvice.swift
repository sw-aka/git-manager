import Foundation

/// Plain explanations for states and Git errors, each with a way forward.
/// Git's own message is always kept beside them.
extension RepoStatus {
    /// Why Sync cannot run or will be refused, or what it will do that is not obvious.
    public var syncNote: String? {
        guard isLoaded else { return nil }
        // Before the detached note: a rebase detaches HEAD, and Git refuses to switch branches during one.
        if unmergedCount > 0 {
            return "\(Self.count(unmergedCount, "file has", "files have")) conflicts. Resolve them in your editor and finish the merge or rebase, then sync."
        }
        if isDetached {
            return "No branch is checked out, so there is nothing to sync. Switch to a branch. If you made commits here, create a branch first to keep them."
        }
        if isUnborn { return "This branch has no commits yet. Make one, then sync." }
        if let upstream, upstreamGone {
            return "\(upstream.displayText) does not exist. It may have been deleted after its pull request was merged; then switch to your main branch. If you still need this branch, push it again in Terminal. If the remote is new and empty, Sync pushes your first commits."
        }
        if let upstream, ahead > 0, behind > 0 {
            return "\(branch.displayText) and \(upstream.displayText) have both changed: \(Self.count(ahead, "commit", "commits")) only here, \(behind) only there. Sync does not combine them. Merge or rebase in your editor or Terminal, then sync."
        }
        guard upstream == nil else { return nil }
        return hasOrigin
            ? "This branch is not linked to a remote branch. Publish Branch creates it on origin."
            : "This repository has no remote named origin, so it exists only here. Add one in Terminal to sync it."
    }

    /// The badge in words.
    public var summary: String {
        guard isLoaded, !isDetached, upstream != nil, !upstreamGone else { return badge.prefix(1).uppercased() + badge.dropFirst() }
        let work = [behind > 0 ? "\(behind) to pull" : nil, ahead > 0 ? "\(ahead) to push" : nil].compactMap { $0 }
        return work.isEmpty ? "Up to date" : work.joined(separator: ", ")
    }
    public var changedFilesText: String {
        dirtyCountText + (dirtyCount == 1 && !dirtyCountIsLowerBound ? " changed file" : " changed files")
    }

    public var publishesBranch: Bool { upstream == nil && canSync }
    public var syncTitle: String { publishesBranch ? "Publish Branch" : "Sync" }

    static func count(_ number: Int, _ one: String, _ many: String) -> String {
        "\(number) \(number == 1 ? one : many)"
    }
}

public enum GitErrorSummary {
    /// Failures that repeat until the user signs in or accepts a key.
    static func isSignInFailure(_ error: String) -> Bool {
        ["Permission denied (", "Too many authentication failures", "could not read Username", "could not read Password",
         "terminal prompts disabled", "Authentication failed", "Host key verification failed"]
            .contains { error.localizedCaseInsensitiveContains($0) }
    }

    /// SSH never reached the host. A connection that was made and then dropped says nothing about the next one,
    /// and neither does a command that ran into its own time limit: SSH then also exits with 255.
    static func isMissingAnswer(_ error: String) -> Bool {
        !isSignInFailure(error) && !error.hasPrefix("Command timed out.")
            && ["ssh: connect to host", "Could not resolve hostname", "timed out during banner exchange"]
            .contains { error.localizedCaseInsensitiveContains($0) }
    }

    /// A short explanation of well-known Git and SSH failures, or nil when the message is not recognised.
    /// `host` is the SSH host of a remote repository, whose Git server is reached from there.
    public static func text(for error: String, host: String? = nil) -> String? {
        let server = host.map { "the Git server from \($0)" } ?? "the Git server"
        // The first match wins, so a specific text comes before a broader one that appears beside it.
        func match(_ rules: [([String], String)], in text: String) -> String? {
            rules.first { $0.0.contains { text.localizedCaseInsensitiveContains($0) } }?.1
        }
        let outcomes: [([String], String)] = [
            (["would be overwritten by merge", "Please commit your changes or stash them", "would lose untracked files in them",
              "Please move or remove them before"],
             "None of your files were changed. The incoming commits touch files you have edited or added, or that Git ignores here; they are listed below. Commit, move or stash them (move ignored ones), then sync."),
            (["stale info"],
             "origin already has a branch with this name. Nothing was pushed. To follow it, run git fetch and git branch -u origin/<branch> in Terminal, then sync."),
            (["must name a ref", "The following submodule paths contain changes that can"],
             "A submodule has commits that were not pushed yet. Nothing was pushed. Push the submodule first, then sync."),
            (["couldn't find remote ref"],
             "A remote branch that Git was asked to fetch does not exist on the server. It may have been deleted after its pull request was merged. Nothing was pulled or pushed."),
            (["would clobber existing tag"],
             "A tag with the same name points to different commits here and on the server. Yours was kept. The message names the tag; decide in Terminal which one to keep."),
            (["Not possible to fast-forward", "Diverging branches"],
             "Your branch and its upstream have both changed. Nothing was overwritten. Merge or rebase in your editor or Terminal, then sync."),
            (["non-fast-forward", "[rejected]"],
             "The server has commits on this branch that are not in yours. Nothing was overwritten. Merge or rebase in your editor or Terminal, then sync."),
            (["You have not concluded your"],
             "A merge or cherry-pick was started but not committed. Finish it with a commit in your editor or Terminal, then sync."),
            (["Exiting because of an unresolved conflict"],
             "Some files have conflicts. Resolve them in your editor and finish the merge or rebase, then sync."),
            (["hook declined", "push declined due to"],
             "The server refused the push because of its own rules, for example a protected branch or a file that is too large. Its reason is below. Your commits are still here."),
            (["refusing to update checked out branch"],
             "The other repository has this branch open, so Git does not allow a push to it. Push to a bare repository, or switch branches there."),
            (["'git-lfs' was not found"],
             "Git LFS is missing, or Git cannot find it. Check that it is installed, then try again."),
            (["remote failed to report status"],
             "The connection ended before the server confirmed the push, so it may or may not have arrived. Refresh to see."),
            // Last: a hook in this repository can print anything, also text that looks like another error.
            (["failed to push some refs"],
             "The push did not go through. The reason is below. It can come from the server, from a hook, or from this repository.")
        ]
        let damage: [([String], String)] = [
            (["No space left on device"],
             "The disk is full. Free some space, then try again."),
            (["insufficient permission for adding an object", "FETCH_HEAD': Permission denied", ".lock': Permission denied",
              ".git/config: Permission denied"],
             "Git may not write in this repository's .git folder, perhaps because Git was once run with sudo. Correct the owner of the folder in Terminal."),
            (["unable to unlink old"],
             "Some files could not be replaced, because they are locked or their folder is read-only for you. Correct that and look at the changed files before you sync again."),
            (["index file smaller than expected", "index file corrupt"],
             "Git's list of files in this repository (the index) is damaged. Run git status in Terminal, and ask for help before you delete anything."),
            (["bad object", ") is corrupt", "appears to be broken"],
             "Git cannot read part of this repository's history, or a branch points to something that is missing. Do not delete the folder. Run git fsck in Terminal, and compare with a fresh clone."),
            (["bad config line"],
             "Git cannot read one of its settings files. The message names the file and the line."),
            (["unknown repository extension", "Expected git repo version"],
             "This repository uses a format that this version of Git does not know. Update Git, then refresh."),
            (["must be run in a work tree"],
             "Git treats this folder as a bare repository, one without files to work on, so Git Manager cannot watch it. Check that the path is right."),
            (["dubious ownership"],
             "Another user owns this folder, so Git refuses to read it. Git's message shows the command that allows it. Use it only if you trust this folder, because a repository can run programs."),
            ([" but expected "],
             "A branch changed while Git was updating it. Another Git command may be running, or two branch names differ only in upper and lower case. Refresh to try again."),
            ([".lock': File exists", "config: File exists"],
             "Another Git command is running in this repository, or one stopped half-way. Try again when it has finished."),
            (["some local refs could not be updated"],
             "A branch on the server has a name that conflicts with an old one remembered here, such as work and work/new. Refresh to remove old names, then sync.")
        ]
        // A key that is not used matters only when the sign-in failed; SSH may have gone on with another key.
        let unusedKeys: [([String], String)] = [
            (["agent refused operation"],
             "Your SSH agent did not allow the key to be used. Unlock it or approve the request, then refresh."),
            (["UNPROTECTED PRIVATE KEY FILE"],
             "SSH ignores a key file because other users can read it. The message names the file; correct its permissions in Terminal.")
        ]
        let general: [([String], String)] = [
            (["The requested URL returned error: 403"],
             "The server refused access. This account may not do that in this repository. Ask its owner for access, or use another account."),
            (["The requested URL returned error: 5"],
             "The Git server has a problem at the moment. Try again later."),
            (["could not read Username", "could not read Password", "terminal prompts disabled", "Authentication failed"],
             host == nil
                ? "Git needs a password that Git Manager cannot ask for. Sign in once in Terminal with a credential helper, or switch this remote to SSH."
                : "Git needs a password that Git Manager cannot ask for. Switch this remote to SSH, because password helpers rarely work over an SSH connection."),
            (["REVOKED HOST KEY DETECTED"],
             "This server's key is marked as revoked, so it must not be trusted. Do not connect; ask its administrator."),
            (["REMOTE HOST IDENTIFICATION HAS CHANGED"],
             "This server's key is not the one SSH remembers. The server may have been reinstalled, or someone may be intercepting the connection. Ask its administrator before you accept the new key."),
            (["Host key verification failed"],
             host.map { "SSH does not know this server yet. If it is \($0), connect to it once in Terminal and check the key. If it is the Git server, do that from \($0)." }
                ?? "SSH does not know this server yet. Connect to it once in Terminal and check the key."),
            (["Bad owner or permissions on"],
             "SSH does not use its settings file because other users can change it. The message names the file; correct its permissions in Terminal."),
            (["Bad configuration option"],
             "SSH does not understand a line in its settings file. The message names the file and line."),
            (["Unable to negotiate with"],
             "SSH and the server have no security method in common, usually because the server is old. Its administrator should update it."),
            (["Permission denied (", "Too many authentication failures"],
             host.map { "SSH sign-in failed. Check that you can connect to \($0) in Terminal without a password, and that \($0) can reach the Git server, for example with agent forwarding." }
                ?? "The Git server did not accept your SSH key. Check that git fetch works in Terminal without asking for a password."),
            (["Could not resolve host", "Failed to connect to", "Connection refused", "Operation timed out", "Connection timed out", "No route to host",
              "Network is unreachable", "Operation too slow", "Connection closed by",
              "Connection reset by", "kex_exchange_identification"],
             "The connection to \(host.map { "\($0) or its Git server" } ?? server) failed. Check your network or VPN, then refresh."),
            (["unexpected disconnect while reading sideband packet", "early EOF"],
             "The connection ended during the transfer. The network may have failed, or the server had a problem. Refresh to try again."),
            (["Command timed out"],
             "Git took too long, so it was stopped. The repository may be very large, or its disk or connection slow. Refresh to try again. If this repeats, run git status in Terminal."),
            (["Repository not found", "does not appear to be a git repository"],
             "The remote repository was not found. Its address may be wrong, or your account has no access to it."),
            (["not a git repository", "cannot change to", " cd:", ":cd:"],
             "Could not open a Git repository at this path. The folder may have been moved, renamed or deleted, its disk may not be connected, you may not have access to it, or the path may be wrong."),
            (["git-lfs", "git lfs"],
             "Git LFS is missing or failed. Check that git lfs works in Terminal, then look at the changed files before you sync again.")
        ]
        // Lines from the server describe its repository, not the one shown here.
        let here = error.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("remote:") }.joined(separator: "\n")
        // A server can also print its own errors without that prefix, before it ends the connection.
        let serverFailed = ["Could not read from remote repository", "the remote end hung up"]
            .contains { error.localizedCaseInsensitiveContains($0) }
        return match(outcomes, in: error)
            ?? (serverFailed ? nil : match(damage, in: here))
            ?? (error.localizedCaseInsensitiveContains("Permission denied (") ? match(unusedKeys, in: error) : nil)
            ?? match(general, in: error)
    }
}
