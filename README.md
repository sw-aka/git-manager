<p align="center"><img src="GitManager/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="112" alt="Git Manager icon"></p>

<h1 align="center">Git Manager</h1>

<p align="center">See which of your Git repositories have changed files or commits to pull or push, on this Mac and over SSH, and sync them safely.</p>

<p align="center"><a href="https://github.com/sw-aka/git-manager/releases/latest"><strong>Download for macOS</strong></a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/overview-dark.png">
  <img alt="Git Manager with repositories grouped in the sidebar, each showing its branch, changed files and commits to pull or push, and the recent commits of the selected repository on the right." src="docs/screenshots/overview-light.png">
</picture>

- **Everything in one list.** Each row shows the branch, changed files, and commits to pull (↓) and push (↑).
- **Local and remote.** Watch folders on this Mac and repositories on any host you reach over SSH.
- **Careful sync.** Sync pulls with fast-forward only, then pushes. It never merges, rebases or stashes your work.
- **Always at hand.** The menu bar shows what needs syncing, even with the window closed.
- **Straight to your editor.** Open any repository in Zed or VS Code, including over SSH.

## Install

Requires macOS 15 or later, on Apple silicon or Intel, and Git from Apple's Command Line Tools (`xcode-select --install`).

1. Download `GitManager-VERSION.zip` from the [latest release](https://github.com/sw-aka/git-manager/releases/latest). If that page has no release yet, [build the app](#build-from-source) instead.
2. Open the ZIP and move **GitManager** to your **Applications** folder.
3. Open it. Git Manager is not notarized by Apple, so macOS blocks it the first time. Choose **Done**, not Move to Trash.
4. Open **System Settings > Privacy & Security**, scroll down to **Security**, and choose **Open Anyway** next to the message about GitManager. Choose **Open Anyway** again and enter an administrator password.

You need to do this only once. Updates installed from inside the app should open without these steps.

<details>
<summary><strong>Verify your download</strong> (optional)</summary>

Download the `.sha256` file from the same release as well. Safari unpacks ZIP files as it downloads them and moves the ZIP to the Trash: put it back in Downloads first, or turn off **Open "safe" files after downloading** in Safari's settings. Then, in Terminal:

```sh
cd ~/Downloads
shasum -a 256 -c GitManager-VERSION.zip.sha256
ditto -x -k GitManager-VERSION.zip verify
codesign --verify --deep --strict verify/GitManager.app
codesign -d --extract-certificates=verify/certificate verify/GitManager.app
shasum -a 256 verify/certificate0
```

The last value must match `SIGNING_CERTIFICATE_SHA256` in [`scripts/release-identity.txt`](scripts/release-identity.txt).

</details>

## Get started

1. Choose **Add Local Folder** and pick a repository, or a folder that contains your projects. Git Manager finds repositories up to two levels down, skipping hidden folders, `node_modules` and linked folders (symbolic links). Add only folders you trust: Git runs commands that a repository's own configuration names, also in repositories added to the folder later. macOS may ask for permission to read the folder.
2. To watch a repository on another machine, choose **Add Remote Repository** and enter an SSH host (an alias from `~/.ssh/config` or `user@host`) and its path there. Paths are suggested as you type.
3. Select a repository to see its last 20 commits, and choose **Sync** when it has something to pull or push.

Git Manager uses your existing Git and SSH setup. It cannot show password prompts, so Git and SSH must already work in Terminal without asking for one: use an SSH agent, or a credential helper for HTTPS. If your SSH agent asks for approval, such as 1Password or a security key, automatic fetching can make it ask again and again: turn it off in Settings or choose a longer interval.

## Sync

![Sync pulls two commits into places-api, a repository on another machine, then pushes two local commits from atlas-web.](docs/screenshots/sync.webp)

Sync runs a fast-forward-only pull, checks that nothing is left unmerged, then pushes. On a branch without an upstream the button reads **Publish Branch** and pushes it to `origin`. If Git is set up to push it somewhere else, Git Manager refuses and says so. If anything fails, Sync stops and shows the error beside the repository. It never overwrites files that Git ignores: if a commit brings a file with the same name, it stops. When your branch and its upstream have both moved on, the pull is refused, and you decide in your editor or Terminal how to combine them. Git Manager says in plain words what is wrong and what to do next, with Git's own message below it.

Git Manager fetches every five minutes; change the interval in Settings, or turn automatic fetching off. A repository that keeps failing is fetched less often, with pauses of up to about two hours. After a failed sign-in it leaves that repository alone until you refresh it, so that repeated attempts cannot lock you out. If an SSH host itself refuses you, this pauses every repository on that host. **Refresh All** fetches immediately. If a repository has too many changes to list, its count is shown as a minimum, such as `46603+`, and Sync is disabled.

For repositories on another machine, Git runs on that machine, so that machine needs access to the Git server. Agent forwarding (`ForwardAgent yes` for that host) lets it use the keys in your agent. If you reach it through a jump host, set `BatchMode yes` for the jump host in `~/.ssh/config` too. Git Manager opens its own SSH connections, so a host that works only through a connection you opened yourself cannot be watched.

## Organize

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/attention-dark.png">
  <img alt="The Needs attention filter, showing only repositories with changes or commits to sync." src="docs/screenshots/attention-light.png">
</picture>

- **Needs attention** shows only repositories with changes, commits to sync, errors, or a branch whose remote branch is missing or not set.
- **Filter** (⌘F) finds repositories by name, path, host or branch.
- **New Group** creates a group. Drag repositories onto it, and drag groups into each other to nest them. Groups can mix local and remote repositories.
- Select several repositories with ⌘ or ⇧ to sync, refresh, move or remove them together. Removing a source stops watching it and never touches files on disk.
- **File > Export / Import Setup** copies your whole watch list to another Mac as readable text. It contains paths and host names, but no credentials. Import only a setup file you trust.

## Editors

The arrow beside the **Open in** button chooses Zed or VS Code, and each repository remembers your choice. Editors must be in `/Applications`, not `~/Applications`. Opening SSH repositories in VS Code needs Microsoft's [Remote - SSH](https://code.visualstudio.com/docs/remote/ssh) extension.

## Updates

Git Manager checks GitHub for a new version once a day and tells you when there is one. Nothing is downloaded or installed until you choose to. Turn the daily check off in Settings, or choose **GitManager > Check for Updates…** at any time. Every update is verified against a key built into the app.

## Uninstall

Quit Git Manager with ⌘Q and move it from Applications to the Trash. To remove its data as well, delete these; some may not exist on your Mac:

- `~/Library/Application Support/GitManager`: your list of repositories and the settings
- `~/Library/Preferences/com.alldeploy.gitmanager.plist`: window and update preferences
- `~/Library/Caches/com.alldeploy.gitmanager`: downloaded updates
- `~/Library/HTTPStorages/com.alldeploy.gitmanager`: network data macOS keeps for update checks
- `~/Library/Saved Application State/com.alldeploy.gitmanager.savedState`: window state macOS keeps

To keep the data somewhere else, for example to try the app with a separate list, quit it and start it from Terminal with `GIT_MANAGER_DATA_DIR` set to a folder: `open --env GIT_MANAGER_DATA_DIR="$HOME/git-manager-test" -a GitManager`.

Closing the window keeps the app in the menu bar. Quitting stops it, including its SSH connections. If Sync is writing files at that moment, Git Manager waits for it, and offers to quit anyway.

## Privacy

Git Manager has no account, analytics or server of its own. It contacts only your Git remotes and SSH hosts, and GitHub to look for updates. Your list of repositories stays in `~/Library/Application Support/GitManager/state.json` on your Mac.

## Build from source

Requires Xcode 27 (other versions are untested).

```sh
git clone https://github.com/sw-aka/git-manager.git
cd git-manager
make build
```

The app is created at `build/GitManager.app`; `make run` opens it. The first build downloads two pinned tools into `vendor/` and checks them: [XcodeGen](https://github.com/yonaskolb/XcodeGen), which generates the Xcode project, and [Sparkle](https://sparkle-project.org), which installs updates. An app you build yourself reports version 0.0.0 and does not look for updates.

## License

Copyright © 2026 sw-aka. Git Manager is free software under the **GNU Affero General Public License, version 3 only** (`AGPL-3.0-only`), without any warranty. See [LICENSE](LICENSE). Sparkle keeps its own license; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
