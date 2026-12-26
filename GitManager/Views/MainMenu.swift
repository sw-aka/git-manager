import AppKit
import GitManagerCore
import SwiftUI

/// What the main window shows, so that the main menu can ask for it too.
@MainActor @Observable
final class MainWindowState {
    /// The Repository menu acts on the selection, which nobody sees while the window is closed.
    var isOpen = false
    var addingRemote = false
    var transferringSetup = false
    var editingGroup: GroupEditorRequest?
    var editingRemote: RemoteRepoSource?
    var pendingRemoval: RemovalConfirmation?
    var focusSearch = false
    var isShowingSheet: Bool { addingRemote || transferringSetup || editingGroup != nil || editingRemote != nil || pendingRemoval != nil }

    func addLocalFolder(to model: AppModel) {
        let panel = NSOpenPanel()
        panel.title = "Add Local Folder"
        panel.message = "Choose a repository, or a folder that contains your projects. Add only folders you trust: Git runs commands that a repository's own configuration names, also in repositories added to the folder later."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        if panel.runModal() == .OK { panel.urls.forEach(model.addLocal) }
    }
}

struct MainMenu: Commands {
    @Bindable var model: AppModel
    let window: MainWindowState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Group {
                Button("Add Local Folder…") { show { window.addLocalFolder(to: model) } }.keyboardShortcut("o")
                Button("Add Remote Repository…") { show { window.addingRemote = true } }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("New Group…") { show { window.editingGroup = GroupEditorRequest() } }.keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Export / Import Setup…") { show { window.transferringSetup = true } }
            }.disabled(window.isShowingSheet)
        }
        CommandGroup(after: .textEditing) {
            Button("Filter Repositories") { show { window.focusSearch = true } }.keyboardShortcut("f")
        }
        CommandGroup(before: .sidebar) {
            Button("All Repositories") { model.needsAttentionOnly = false }.keyboardShortcut("1")
            Button("Needs Attention") { model.needsAttentionOnly = true }.keyboardShortcut("2")
            Divider()
        }
        CommandMenu("Repository") {
            let repo = model.selectedRepo
            Group {
                if let repo {
                    SyncButton(repo: repo, model: model).keyboardShortcut("s", modifiers: [.command, .option])
                } else {
                    let syncable = model.selectedSyncRepos
                    Button(syncable.isEmpty ? "Sync" : "Sync \(syncable.count) Selected") {
                        Task { await RepositoryActions.sync(syncable, in: model) }
                    }
                    .keyboardShortcut("s", modifiers: [.command, .option]).disabled(syncable.isEmpty)
                }
                Button(model.selection.count > 1 ? "Refresh Selected" : "Refresh") {
                    Task { if let repo { await model.refresh(repo.id) } else { await model.refreshSelected() } }
                }
                .keyboardShortcut("r").disabled(model.selection.allSatisfy(model.showsProgress))
                Button("Open in \(repo.map { model.preferredEditor(for: $0.id).name } ?? "Editor")") {
                    if let repo { Task { await model.openRepository(repo.id) } }
                }.keyboardShortcut("o", modifiers: [.command, .option]).disabled(repo == nil)
                if let repo { RepositoryLocationItems(repo: repo) }
            }.disabled(!window.isOpen)
            Divider()
            Button("Refresh All") { Task { await model.refreshAll() } }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model.isRefreshing)
        }
    }

    private func show(_ action: () -> Void) {
        AppWindows.openMain(using: openWindow)
        action()
    }
}
