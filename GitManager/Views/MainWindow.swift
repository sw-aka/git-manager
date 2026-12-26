import GitManagerCore
import SwiftUI
import AppKit

struct MainWindow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var model: AppModel
    @Bindable var window: MainWindowState
    @State private var dragState = SidebarDragState()
    @FocusState private var searchFocused: Bool

    private var localSources: [RepoSource] {
        model.sources.filter { if case .local = $0 { true } else { false } }
    }
    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                filterButton("All (\(model.repos.count))", symbol: "tray.full", needsAttention: false)
                filterButton("Needs attention (\(model.repos.filter(\.status.needsAttention).count))",
                             symbol: "exclamationmark.circle", needsAttention: true)

                ForEach(model.sidebarItems) { item in
                    switch item {
                    case .group(let entry, let count, let attention):
                        GroupHeaderRow(model: model, group: entry.group, depth: entry.depth, count: count, attention: attention,
                                       dragState: dragState, newSubgroup: newSubgroup,
                                       rename: { window.editingGroup = GroupEditorRequest(group: $0) })
                            .selectionDisabled()
                    case .ungrouped(let count, let attention):
                        GroupHeaderRow(model: model, group: nil, depth: 0, count: count, attention: attention,
                                       dragState: dragState, newSubgroup: newSubgroup,
                                       rename: { window.editingGroup = GroupEditorRequest(group: $0) })
                            .selectionDisabled()
                    case .repository(let repo, let depth, let canMove):
                        RepoRow(repo: repo, model: model, requestRemoval: requestRemoval, editSource: editSource,
                                newGroup: newGroup, dragState: dragState, canMove: canMove)
                            .padding(.leading, CGFloat(depth) * 16 + 12)
                            .contentShape(Rectangle())
                            .tag(repo.id)
                            .overlay {
                                SidebarDragSource(payload: .repository(repo.id), state: dragState,
                                                  preview: dragPreview(repo),
                                                  select: { if !model.selection.contains(repo.id) { model.selection = [repo.id] } })
                            }
                    case .empty(let groupID, let depth):
                        Text(model.repos.isEmpty ? emptyListText : "Drag repositories here")
                            .font(.caption).foregroundStyle(Color.quiet)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, CGFloat(depth) * 16 + 12)
                            .padding(.vertical, 4)
                            .repositoryDropTarget(model: model, groupID: groupID, dragState: dragState)
                            .selectionDisabled()
                    case .noMatches:
                        Text(model.searchText.isEmpty ? "Nothing needs attention" : "No matching repositories")
                            .font(.callout).foregroundStyle(Color.quiet)
                            .selectionDisabled()
                    }
                }

                if !localSources.isEmpty {
                    Section {
                        ForEach(localSources) { source in
                            HStack {
                                Label(source.title, systemImage: "folder")
                                Spacer()
                                Text("\(model.repos.filter { $0.sourceIDs.contains(source.id) }.count)")
                                    .foregroundStyle(Color.quiet)
                                if let issues = model.sourceScanErrors[source.id], !issues.isEmpty {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityLabel("Some folders could not be scanned")
                                        .help(issues.map { "\($0.path.displayText): \($0.message.displayText)" }.joined(separator: "\n"))
                                }
                            }
                            .font(.caption)
                            .help(localPath(source))
                            .contextMenu {
                                Button("Change Folder…") { editSource(source.id) }
                                Button("Remove Source…", role: .destructive) { requestRemoval([source.id], false) }
                            }
                        }
                    } header: { Text("Source Folders").foregroundStyle(Color.quiet) }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $model.searchText, placement: .sidebar, prompt: "Filter")
            .searchFocused($searchFocused)
            .onChange(of: window.focusSearch, initial: true) {
                guard window.focusSearch else { return }
                window.focusSearch = false
                searchFocused = true
            }
            .onDeleteCommand {
                requestRemoval(model.selectedRemovalPlan.sourceIDs, model.selection.count > 1)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 290, max: 420)
        } detail: {
            if let repo = model.selectedRepo {
                RepoDetail(repo: repo, model: model, requestRemoval: requestRemoval, editSource: editSource).id(repo.id)
            } else if model.selectedRepos.count > 1 {
                selectionSummary
            } else {
                ContentUnavailableView {
                    Label(model.sources.isEmpty ? "Git Manager" : model.repos.isEmpty ? "No repositories" : "No repository selected", systemImage: "arrow.triangle.branch")
                } description: {
                    Text(model.sources.isEmpty
                         ? "Add a local folder or a remote repository to start watching Git."
                         : model.repos.isEmpty ? emptyListText
                         : "Select one to see its branch and recent commits.")
                } actions: {
                    // With repositories in the list, the next step is to select one.
                    if model.sources.isEmpty {
                        Button("Add Local Folder…", action: addLocal).buttonStyle(.borderedProminent)
                        Button("Add Remote Repository…") { window.addingRemote = true }
                        Button("Import Setup…") { window.transferringSetup = true }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Add Local Folder…", systemImage: "folder.badge.plus", action: addLocal)
                    .help("Add a local folder (⌘O)")
                Button("Add Remote Repository…", systemImage: "network") { window.addingRemote = true }
                    .help("Add a repository on another computer over SSH (⇧⌘O)")
                Button("New Group…", systemImage: "rectangle.3.group") { newGroup([]) }
                    .help("Create a group (⇧⌘N)")
                Button { Task { await model.refreshAll() } } label: {
                    Label(model.isRefreshing ? "Refreshing…" : "Refresh All", systemImage: "arrow.clockwise")
                }
                .disabled(model.isRefreshing)
                .help(model.isRefreshing ? "Refreshing…" : "Fetch and check every repository (⇧⌘R)")
            }
        }
        .onAppear { window.isOpen = true }
        .onDisappear { window.isOpen = false }
        .sheet(isPresented: $window.transferringSetup) { ConfigurationTransferView(model: model) }
        .sheet(isPresented: $window.addingRemote) { AddRemoteSheet(model: model) }
        .sheet(item: $window.editingRemote) { AddRemoteSheet(model: model, editing: $0) }
        .sheet(item: $window.editingGroup) { GroupNameSheet(model: model, request: $0) }
        .sheet(isPresented: Binding(
            get: { window.pendingRemoval != nil }, set: { if !$0 { window.pendingRemoval = nil } }
        )) {
            if let confirmation = window.pendingRemoval {
                RemovalConfirmationSheet(confirmation: confirmation, cancel: { window.pendingRemoval = nil },
                                         remove: { confirmRemoval(confirmation) })
            }
        }
        .alert("Git Manager", isPresented: Binding(
            get: { model.message != nil }, set: { if !$0 { model.message = nil } }
        )) {
            Button("OK") { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

    private func filterButton(_ title: String, symbol: String, needsAttention: Bool) -> some View {
        let isOn = model.needsAttentionOnly == needsAttention
        return Button { model.needsAttentionOnly = needsAttention } label: {
            // The sidebar tints icons by itself, so the icon needs its own color.
            Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(isOn ? Color.accentColor : Color.quiet) }
                .foregroundStyle(isOn ? Color.accentColor : Color.quiet)
                .fontWeight(isOn ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var emptyListText: String {
        if model.sources.isEmpty {
            return "No repositories yet" + (model.damagedListPath.map { ". An older list that could not be read was kept at \($0)." } ?? "")
        }
        if model.isRefreshing { return "Looking for repositories…" }
        return "No Git repositories found. Git Manager looks two folder levels down."
    }

    private func dragPreview(_ repo: RepoRecord) -> SidebarDragPreview {
        let several = model.selection.contains(repo.id) && model.selection.count > 1
        return SidebarDragPreview(name: several ? "\(model.selection.count) repositories" : repo.location.name,
                                  detail: several ? nil : repo.status.branch.displayText, symbol: "arrow.triangle.branch",
                                  colorScheme: colorScheme)
    }

    private func newSubgroup(_ parentID: UUID) {
        window.editingGroup = GroupEditorRequest(parentID: parentID)
    }

    private func newGroup(_ repositoryIDs: Set<String>) {
        window.editingGroup = GroupEditorRequest(repositoryIDs: repositoryIDs)
    }

    private var selectionSummary: some View {
        let syncable = model.selectedSyncRepos
        let syncableIDs = Set(syncable.map(\.id))
        let visibleIDs = Set(model.visibleRepos.map(\.id))
        let hiddenCount = model.selectedRepos.filter { !visibleIDs.contains($0.id) }.count
        return VStack(alignment: .leading, spacing: 12) {
            Text("\(model.selectedRepos.count) repositories selected").font(.title2.bold())
            if hiddenCount > 0 {
                Label("The filter hides \(hiddenCount) of them. Actions here apply to all selected repositories.",
                      systemImage: "line.3.horizontal.decrease.circle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Sync \(syncable.count)", systemImage: "arrow.triangle.2.circlepath") {
                    Task { await RepositoryActions.sync(syncable, in: model) }
                }
                .disabled(syncable.isEmpty)
                .help(syncable.isEmpty ? "None of these can be synced now"
                      : "Syncs " + syncable.map(\.location.name).joined(separator: ", "))
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refreshSelected() } }
                    .disabled(model.selection.allSatisfy(model.showsProgress))
                RepositoryGroupMenu(model: model, repositoryIDs: model.selection, newGroup: newGroup).fixedSize()
                Spacer()
                Menu {
                    Button(model.selectedRemovalPlan.removeTitle, role: .destructive) {
                        requestRemoval(model.selectedRemovalPlan.sourceIDs, true)
                    }
                    .disabled(model.selectedRemovalPlan.entries.isEmpty)
                } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                    .menuIndicator(.hidden).fixedSize().help("More actions")
            }
            if syncable.count < model.selectedRepos.count {
                Text("Sync leaves out repositories that are up to date, not linked to a remote branch, or need a decision first.")
                    .font(.caption).foregroundStyle(Color.quiet).fixedSize(horizontal: false, vertical: true)
            }
            List(model.selectedRepos) { repo in
                HStack {
                    Text(repo.location.name).lineLimit(1).truncationMode(.middle).help(repo.location.displayPath)
                    Spacer()
                    if model.showsProgress(repo.id) { ProgressView().controlSize(.mini) }
                    Text(repo.status.isStale ? "Could not be checked" : repo.status.summary)
                        .font(.callout).foregroundStyle(Color.quiet).fixedSize()
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .opacity(syncableIDs.contains(repo.id) ? 1 : 0)
                        .help(syncableIDs.contains(repo.id) ? "Sync includes this repository" : "")
                        .accessibilityLabel("Sync includes this repository")
                        .accessibilityHidden(!syncableIDs.contains(repo.id))
                }
                .accessibilityElement(children: .combine)
            }
            .listStyle(.plain)
        }
        .padding(24)
        // The zeros keep wrapped text from setting the minimum height, as in RepoDetail.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Selection")
    }

    private func requestRemoval(_ sourceIDs: Set<UUID>, _ isBulk: Bool) {
        let plan = SourceRemovalPlan(sourceIDs: sourceIDs, sources: model.sources, repos: model.repos)
        guard !plan.entries.isEmpty else { return }
        window.pendingRemoval = RemovalConfirmation(plan: plan, isBulk: isBulk || plan.entries.count > 1)
    }

    private func confirmRemoval(_ confirmation: RemovalConfirmation) {
        // Validation and removal are synchronous on the main actor, so a rescan
        // cannot change membership between this check and the state update.
        switch confirmation.plan.confirmationDecision(sources: model.sources, repos: model.repos) {
        case .proceed(let current):
            window.pendingRemoval = nil
            model.removeSources(current.sourceIDs)
        case .reconfirm(let current):
            var updated = confirmation
            updated.plan = current
            updated.requiresReconfirmation = true
            window.pendingRemoval = updated
        case .noOp:
            window.pendingRemoval = nil
        }
    }

    private func localPath(_ source: RepoSource) -> String {
        if case .local(let folder) = source { folder.path.displayText } else { "" }
    }
    private func editSource(_ sourceID: UUID) {
        switch model.sources.first(where: { $0.id == sourceID }) {
        case .remote(let remote): window.editingRemote = remote
        case .local(let folder): changeFolder(folder)
        case nil: break
        }
    }
    private func changeFolder(_ folder: LocalFolderSource) {
        let panel = NSOpenPanel()
        panel.title = "Change Folder"
        panel.message = "Choose a new folder to replace \(folder.path.displayText)."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: folder.path)
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try model.updateLocal(folder.id, to: url) }
        catch { model.message = error.localizedDescription }
    }
    private func addLocal() { window.addLocalFolder(to: model) }
}
