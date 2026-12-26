import AppKit
import GitManagerCore
import SwiftUI

/// Actions shared by the detail view, the row menu, the menu bar and the main menu.
@MainActor
enum RepositoryActions {
    static func sync(_ repo: RepoRecord, in model: AppModel) async { await sync([repo], in: model) }

    static func sync(_ repos: [RepoRecord], in model: AppModel) async {
        if let outcome = await model.sync(repos) { AccessibilityNotification.Announcement(outcome).post() }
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
    /// Copies the message at once, and again in full when the list holds only its beginning.
    static func copyMessage(of commit: Commit, in location: RepoLocation) {
        copy(commit.subject)
        let copied = NSPasteboard.general.changeCount
        Task {
            guard let whole = await RepoService(location: location).cutOffSubject(of: commit),
                  NSPasteboard.general.changeCount == copied else { return }
            copy(whole)
        }
    }
}

struct SyncButton: View {
    let repo: RepoRecord
    let model: AppModel

    var body: some View {
        Button(repo.status.syncTitle) { Task { await RepositoryActions.sync(repo, in: model) } }
            .disabled(model.showsProgress(repo.id) || !repo.status.canSync)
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
