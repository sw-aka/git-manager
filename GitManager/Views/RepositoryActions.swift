import AppKit
import GitManagerCore
import SwiftUI

/// Actions shared by the detail view, the row menu, the menu bar and the main menu.
@MainActor
enum RepositoryActions {
    static func sync(_ repo: RepoRecord, in model: AppModel, roundStart: Date? = nil) async {
        await model.sync(repo.id, roundStart: roundStart)
        guard let result = model.repos.first(where: { $0.id == repo.id }) else { return }
        let outcome = result.status.error == nil ? "\(repo.location.name) synced" : "Sync failed for \(repo.location.name)"
        AccessibilityNotification.Announcement(outcome).post()
    }

    static func sync(_ repos: [RepoRecord], in model: AppModel) async {
        let started = Date()
        await withTaskGroup(of: Void.self) { group in
            for repo in repos { group.addTask { await sync(repo, in: model, roundStart: started) } }
        }
    }

    static func localURL(_ repo: RepoRecord) -> URL? {
        guard case .local = repo.location.source else { return nil }
        return URL(fileURLWithPath: repo.location.path, isDirectory: true)
    }

    static func openInTerminal(_ url: URL) {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct SyncButton: View {
    let repo: RepoRecord
    let model: AppModel

    var body: some View {
        Button(repo.status.syncTitle) { Task { await RepositoryActions.sync(repo, in: model) } }
            .disabled(model.busy.contains(repo.id) || !repo.status.canSync)
    }
}

/// Ways to reach the repository outside Git Manager.
struct RepositoryLocationItems: View {
    let repo: RepoRecord

    var body: some View {
        if let url = RepositoryActions.localURL(repo) {
            Button("Open in Terminal") { RepositoryActions.openInTerminal(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Button("Copy Path") { RepositoryActions.copy(repo.location.path) }
    }
}
