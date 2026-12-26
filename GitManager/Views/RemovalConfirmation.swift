import Foundation
import GitManagerCore
import SwiftUI

extension SourceRemovalPlan {
    var removeTitle: String { entries.count == 1 ? "Remove 1 Source…" : "Remove \(entries.count) Sources…" }
}

struct RemovalConfirmation {
    var plan: SourceRemovalPlan
    let isBulk: Bool
    var requiresReconfirmation = false

    var question: String {
        let prompt: String
        if !isBulk, let entry = plan.entries.first, plan.entries.count == 1 {
            switch entry.source {
            case .local(let folder):
                prompt = "Stop watching the folder \(folder.path.displayText) and its \(repositories(entry.repositoryCount))?"
            case .remote(let remote):
                let name = (remote.path as NSString).lastPathComponent.displayText
                prompt = "Stop watching \(name) (\(remote.host):\(remote.path.displayText))?"
                    + (remote.port.map { "\nSSH port: \($0)." } ?? "")
            }
        } else {
            prompt = "Stop watching \(plan.entries.count) sources (\(repositories(plan.repositoryCount)))?"
        }
        return prompt
    }
}

func repositories(_ count: Int) -> String { count == 1 ? "1 repository" : "\(count) repositories" }

struct RemovalConfirmationSheet: View {
    let confirmation: RemovalConfirmation
    let cancel: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // A long path must not push out the sentence below it; the list shows the whole path.
            Text(confirmation.question).font(.headline).lineLimit(3).truncationMode(.middle)
            Text("Files on disk are not changed.").font(.headline).fixedSize(horizontal: false, vertical: true)
            if confirmation.requiresReconfirmation {
                Text("The repositories changed while this was open. Please confirm again.")
                    .foregroundStyle(Color.quiet)
            }
            List(confirmation.plan.entries) { entry in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name(entry.source)).font(.body.weight(.semibold))
                        Text(path(entry.source)).font(.caption).foregroundStyle(Color.quiet)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                    Text(repositories(entry.repositoryCount)).font(.caption)
                        .fixedSize()
                }
                .padding(.vertical, 3)
            }
            .listStyle(.plain)
            if confirmation.plan.retainedRepositoryCount > 0 {
                Text("\(repositories(confirmation.plan.retainedRepositoryCount)) will stay in Git Manager because another source provides \(confirmation.plan.retainedRepositoryCount == 1 ? "it" : "them").")
                    .font(.caption).foregroundStyle(Color.quiet)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.defaultAction)
                Button("Remove", role: .destructive, action: remove)
            }
        }
        .padding(20)
        .frame(width: 540, height: confirmation.plan.entries.count > 2 ? 400 : 310)
        .onExitCommand(perform: cancel)
    }

    private func name(_ source: RepoSource) -> String {
        switch source {
        case .local: source.title
        case .remote(let remote): (remote.path as NSString).lastPathComponent.displayText
        }
    }

    private func path(_ source: RepoSource) -> String {
        switch source {
        case .local(let folder): folder.path.displayText
        case .remote(let remote):
            "\(remote.host):\(remote.path.displayText)" + (remote.port.map { " [port \($0)]" } ?? "")
        }
    }
}
