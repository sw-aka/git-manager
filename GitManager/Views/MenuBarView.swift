import GitManagerCore
import SwiftUI
import AppKit

struct MenuBarView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.syncRepos.isEmpty { Text("No repositories need sync") }
        ForEach(model.syncRepos) { repo in
            Menu("\(repo.location.name): \(repo.status.summary)") {
                Text(repo.location.displayPath)
                SyncButton(repo: repo, model: model)
                OpenInEditorMenu(repo: repo, model: model, opened: { AppWindows.showMessage(of: model, using: openWindow) })
                Divider()
                if repo.status.error != nil { Text("There is a problem. Git Manager shows the details.") }
                Button("Show in Git Manager") { show(repo) }
            }
        }
        if !model.uncheckedRepos.isEmpty {
            Menu(model.uncheckedRepos.count == 1 ? "1 repository could not be checked"
                 : "\(model.uncheckedRepos.count) repositories could not be checked") {
                ForEach(model.uncheckedRepos) { repo in
                    Button(repo.location.name) { show(repo) }
                }
            }
        }
        Divider()
        Button(model.isRefreshing ? "Refreshing…" : "Refresh All") { Task { await model.refreshAll() } }
            .disabled(model.isRefreshing)
        Button("Open Window") {
            AppWindows.openMain(using: openWindow)
        }
        SettingsLink { Text("Settings…") }
        Divider()
        // Through the action, because a direct call while the app waits for a merge would quit at once.
        // It is refused while a notice is open; bring that to the front instead of doing nothing.
        Button("Quit Git Manager") {
            guard !NSApp.sendAction(#selector(NSApplication.terminate(_:)), to: nil, from: nil) else { return }
            NSApp.activate(ignoringOtherApps: true)
            NSApp.modalWindow?.makeKeyAndOrderFront(nil)
        }.keyboardShortcut("q")
    }

    private func show(_ repo: RepoRecord) {
        model.selection = [repo.id]
        AppWindows.openMain(using: openWindow)
    }
}
