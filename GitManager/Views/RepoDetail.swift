import GitManagerCore
import SwiftUI

struct RepoDetail: View {
    let repo: RepoRecord
    let model: AppModel
    let requestRemoval: (Set<UUID>, Bool) -> Void
    let editSource: (UUID) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var status: RepoStatus { repo.status }
    private var isBusy: Bool { model.showsProgress(repo.id) }
    private var isSyncing: Bool { model.syncing.contains(repo.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header.padding([.horizontal, .top], 24)
            if let error = status.error { ErrorBox(error: error, host: host).padding(.horizontal, 24) }
            Text("Recent commits").font(.headline).padding(.horizontal, 24)
            commits
        }
        // Without the zeros, wrapped text at its narrowest sets the minimum height and the window's content
        // grows far beyond the window.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(repo.location.name)
    }

    private var host: String? {
        if case .remote(let remote) = repo.location.source { remote.host } else { nil }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(repo.location.name).font(.largeTitle.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                if model.showsProgress(repo.id) {
                    ProgressView().controlSize(.small).accessibilityLabel(isSyncing ? "Syncing" : "Updating")
                }
            }
            Text(repo.location.displayPath).font(.callout.monospaced()).foregroundStyle(Color.quiet).textSelection(.enabled)
            if status.isLoaded {
                HStack(spacing: 16) {
                    Label(status.branch.displayText, systemImage: "arrow.triangle.branch")
                        .lineLimit(1).truncationMode(.middle).help(status.branch.displayText)
                    Text(status.isStale ? "Last known: \(status.summary)" : status.summary)
                        .fontWeight(status.needsSync && !status.isStale ? .semibold : .regular).fixedSize()
                    if status.dirtyCount > 0 || status.dirtyCountIsLowerBound {
                        // The color stays in the dot; orange text is hard to read on white.
                        Label { Text(status.changedFilesText) } icon: {
                            Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(.orange)
                        }.fixedSize()
                    }
                }.font(.callout)
            }
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                Text([status.upstream.map { "Upstream: \($0.displayText)" }, freshness].compactMap { $0 }.joined(separator: "  ·  "))
            }.font(.caption).foregroundStyle(Color.quiet)
            if repo.locations.count > 1 {
                Text("Provided by: " + repo.locations.map { $0.source.title }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(Color.quiet)
            }
            if case .local(let folder) = repo.location.source, folder.path != repo.location.path {
                Text("Source folder: \(folder.path.displayText)").font(.caption).foregroundStyle(Color.quiet)
            }
            if status.isStale {
                Label { Text("The last check failed, so these values may be old and Sync is off. Refresh to try again.") } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }.font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            actions
            if let note = status.syncNote {
                Label(note, systemImage: "info.circle").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var freshness: String {
        if !status.isLoaded { return isBusy ? "Checking…" : status.error == nil ? "Not checked yet" : "Check failed" }
        return status.lastFetch.map { "Last fetched \(RelativeTime.string($0))" } ?? "Not fetched yet"
    }

    private var actions: some View {
        HStack {
            syncButton
            OpenInEditorMenu(repo: repo, model: model)
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh(repo.id) } }.disabled(isBusy)
            Spacer()
            Menu {
                RepositoryLocationItems(repo: repo)
                Divider()
                EditSourceAction(repo: repo, model: model, editSource: editSource)
                RemoveSourceAction(repo: repo, model: model, requestRemoval: requestRemoval)
            } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                .menuIndicator(.hidden).fixedSize().help("More actions")
        }
    }

    @ViewBuilder private var syncButton: some View {
        let button = Button { Task { await RepositoryActions.sync(repo, in: model) } } label: {
            Label { Text(status.syncTitle) } icon: {
                Image(systemName: "arrow.triangle.2.circlepath").symbolEffect(.rotate, isActive: isSyncing && !reduceMotion)
            }
        }
        .disabled(isBusy || !status.canSync)
        .help(status.publishesBranch ? "Creates this branch on origin and pushes it"
              : "Pulls new commits if that needs no merge, then pushes yours")
        // Sync refuses a branch that changed on both sides, so it must not look like the next step.
        let isNextStep = status.needsSync && status.canSync && !(status.ahead > 0 && status.behind > 0)
        if isNextStep { button.buttonStyle(.borderedProminent) } else { button }
    }

    @ViewBuilder private var commits: some View {
        if repo.commits.isEmpty && isBusy {
            ProgressView("Loading commits…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if repo.commits.isEmpty {
            ContentUnavailableView(status.error == nil ? "No commits yet" : "Commits could not be loaded", systemImage: "clock")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(repo.commits) { commit in
                CommitRow(commit: commit, location: repo.location)
                    .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowBackground(Color.clear)
            }.listStyle(.plain)
                // Rows inserted into a live List keep an estimated height that clips their second line.
                .id(repo.commits.map(\.id))
        }
    }
}

private struct CommitRow: View {
    let commit: Commit
    let location: RepoLocation

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(commit.subject.displayText).font(.body.weight(commit.isUnpushed ? .semibold : .regular)).textSelection(.enabled)
                Spacer()
                if commit.isUnpushed {
                    // Not orange: that means changed files, which are not committed yet.
                    Text("↑ Unpushed").font(.caption).accessibilityLabel("Unpushed")
                        .padding(.horizontal, 7).padding(.vertical, 2).background(Color.primary.opacity(0.1), in: Capsule())
                }
            }
            HStack {
                Text(commit.shortHash).font(.caption.monospaced())
                Text(commit.author.displayText).font(.caption)
                Spacer()
                TimelineView(.periodic(from: .now, by: 60)) { _ in Text(RelativeTime.string(commit.date)) }.font(.caption).help(commit.date.formatted(date: .long, time: .shortened))
            }.foregroundStyle(Color.quiet)
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([commit.subject.displayText, commit.isUnpushed ? "Unpushed" : nil, commit.author.displayText, RelativeTime.string(commit.date)]
            .compactMap { $0 }.joined(separator: ", "))
        .contextMenu {
            Button("Copy Commit Hash") { RepositoryActions.copy(commit.hash) }
            Button("Copy Message") { RepositoryActions.copyMessage(of: commit, in: location) }
        }
    }
}

/// A plain explanation when the error is a known one, always with the original message.
private struct ErrorBox: View {
    let error: String
    let host: String?

    var body: some View {
        let summary = GitErrorSummary.text(for: error, host: host)
        VStack(alignment: .leading, spacing: 8) {
            Label { Text(summary ?? "Something went wrong. Details:") } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }.font(.callout).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(error).font(.caption.monospaced()).foregroundStyle(Color.quiet)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}
