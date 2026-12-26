import AppKit
import GitManagerCore
import SwiftUI

struct RepoRow: View {
    let repo: RepoRecord
    let model: AppModel
    let requestRemoval: (Set<UUID>, Bool) -> Void
    let editSource: (UUID) -> Void
    let newGroup: (Set<String>) -> Void
    let dragState: SidebarDragState
    let canMove: SidebarItem.Moves
    @Environment(\.backgroundProminence) private var backgroundProminence
    /// Orange disappears on the selection color.
    private var warningColor: Color { backgroundProminence == .increased ? .white : .orange }
    private var isBusy: Bool { model.showsProgress(repo.id) }
    private static let bodyXHeight = NSFont.preferredFont(forTextStyle: .body).xHeight
    private static let captionXHeight = NSFont.preferredFont(forTextStyle: .caption1).xHeight

    private var host: String? {
        if case .remote(let remote) = repo.location.source { remote.host } else { nil }
    }

    /// Short: a screen reader would read the whole output of Git before the next row.
    private var errorText: String? {
        repo.status.error.map { "Repository error: \(GitErrorSummary.brief(for: $0, host: host))" }
    }

    private var accessibilitySummary: String {
        guard repo.status.isLoaded else {
            return [repo.location.name, host.map { "on \($0)" }, isBusy ? "Updating" : repo.status.error == nil ? "Not checked" : "Check failed", errorText]
                .compactMap { $0 }.joined(separator: ", ")
        }
        var parts = [repo.location.name, "Branch \(repo.status.branch.displayText)",
                     "\(repo.status.behind) behind", "\(repo.status.ahead) ahead",
                     repo.status.dirtyCountIsLowerBound
                         ? "At least \(repo.status.dirtyCount) changed files"
                         : repo.status.changedFilesText]
        if repo.status.upstream == nil || repo.status.upstreamGone { parts.append(repo.status.badge) }
        if let host { parts.insert("on \(host)", at: 1) }
        if repo.status.isStale { parts.append("Not up to date") }
        if model.showsProgress(repo.id) { parts.append("Updating") }
        if let errorText { parts.append(errorText) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 6) {
            // A branch cut down to a letter or two says nothing; the tooltip has it in full.
            ViewThatFits(in: .horizontal) {
                nameAndBranch(showsBranch: repo.status.isLoaded)
                nameAndBranch(showsBranch: false)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if model.showsProgress(repo.id) { ProgressView().controlSize(.mini) }
                if let error = repo.status.error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(warningColor).help(error).accessibilityLabel(errorText ?? "")
                }
                if repo.status.dirtyCount > 0 || repo.status.dirtyCountIsLowerBound {
                    HStack(spacing: 3) {
                        Circle().fill(warningColor).frame(width: 6, height: 6)
                        Text(repo.status.dirtyCountText)
                    }.help(repo.status.dirtyCountIsLowerBound
                           ? "At least \(repo.status.dirtyCount) changed files; there are too many to list"
                           : repo.status.changedFilesText)
                }
                if repo.status.upstream == nil || repo.status.upstreamGone {
                    // The error symbol already says that a repository could not be checked.
                    if repo.status.isLoaded || repo.status.error == nil {
                        Text(repo.status.badge)
                            .foregroundStyle(Color.quiet)
                            .help(repo.status.syncNote ?? "Not checked yet")
                    }
                } else {
                    HStack(spacing: 4) {
                        Text("↓\(repo.status.behind)")
                            .foregroundStyle(repo.status.behind == 0 ? Color.quiet : Color.primary)
                            .fontWeight(repo.status.behind == 0 ? .regular : .semibold)
                        Text("↑\(repo.status.ahead)")
                            .foregroundStyle(repo.status.ahead == 0 ? Color.quiet : Color.primary)
                            .fontWeight(repo.status.ahead == 0 ? .regular : .semibold)
                    }
                    .monospacedDigit()
                    .help(repo.status.upstream?.displayText ?? "No upstream configured")
                }
            }
            .font(.caption)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
        .padding(.vertical, 4)
        .opacity(repo.status.isStale ? 0.8 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityActions { if repo.status.canSync && !isBusy { SyncButton(repo: repo, model: model) } }
        .help(repo.location.displayPath + "\nBranch: \(repo.status.branch.displayText)\nDrag to reorder or move to a group.")
        .repositoryDropTarget(model: model, groupID: model.organization.groupByRepository[repo.id],
                              dragState: dragState, before: repo.id)
        .contextMenu {
            SyncButton(repo: repo, model: model)
            OpenInEditorMenu(repo: repo, model: model)
            Button("Refresh") { Task { await model.refresh(repo.id) } }.disabled(isBusy)
            RepositoryLocationItems(repo: repo)
            Divider()
            RepositoryGroupMenu(model: model,
                                repositoryIDs: model.selection.contains(repo.id) ? model.selection : [repo.id],
                                newGroup: newGroup)
            Button("Move Up") { model.moveRepository(repo.id, by: -1) }
                .disabled(!canMove.up)
            Button("Move Down") { model.moveRepository(repo.id, by: 1) }
                .disabled(!canMove.down)
            Divider()
            EditSourceAction(repo: repo, model: model, editSource: editSource)
            RemoveSourceAction(repo: repo, model: model, requestRemoval: requestRemoval, allowsBulkRemoval: true)
        }
    }

    private func nameAndBranch(showsBranch: Bool) -> some View {
        let bodyXHeight = Self.bodyXHeight
        let captionXHeight = Self.captionXHeight
        return HStack(alignment: .xHeightCenter, spacing: 6) {
            Text(repo.location.name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .alignmentGuide(.xHeightCenter) { $0[.firstTextBaseline] - bodyXHeight / 2 }
            if let host {
                Image(systemName: "network").font(.caption2).foregroundStyle(Color.quiet).help("On \(host)")
            }
            if showsBranch {
                Text(repo.status.branch.displayText)
                    .font(.caption)
                    .foregroundStyle(Color.quiet)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 36, idealWidth: 36, maxWidth: .infinity, alignment: .leading)
                    .alignmentGuide(.xHeightCenter) { $0[.firstTextBaseline] - captionXHeight / 2 }
            }
        }
    }
}

private extension VerticalAlignment {
    /// Middle of the lowercase letters, so mixed-size text looks vertically centered.
    enum XHeightCenter: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }

    static let xHeightCenter = VerticalAlignment(XHeightCenter.self)
}
