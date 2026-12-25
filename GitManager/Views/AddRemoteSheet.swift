import GitManagerCore
import SwiftUI

struct AddRemoteSheet: View {
    let model: AppModel
    /// The source being edited; nil adds a new remote repository.
    let editing: RemoteRepoSource?
    @Environment(\.dismiss) private var dismiss
    @State private var host: String
    @State private var port: String
    @State private var path: String
    @State private var error: String?
    @State private var pathFocused = false
    @State private var listings: [ListingKey: [String]] = [:]
    @State private var highlighted = 0
    @State private var suggestionsHidden = false
    @State private var choseWithArrows = false
    @State private var failedListing: ListingKey?
    /// Not asked again while typing: each try may count as a failed sign-in and lock the user out.
    @State private var unreachableHosts: Set<ListingKey> = []
    private let lister = RemoteDirectoryLister()

    /// One remote directory listing; suggestions are filtered locally while typing within it.
    private struct ListingKey: Hashable {
        let host: String
        let port: Int?
        let directory: String
        var wholeHost: Self { Self(host: host, port: port, directory: "") }
    }

    init(model: AppModel, editing: RemoteRepoSource? = nil) {
        self.model = model
        self.editing = editing
        _host = State(initialValue: editing?.host ?? "")
        _port = State(initialValue: editing?.port.map(String.init) ?? "")
        _path = State(initialValue: editing?.path ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(editing == nil ? "Add Remote Repository" : "Edit Remote Repository").font(.title2.bold())
            Form {
                TextField("SSH host", text: $host, prompt: Text("alias or user@host"))
                TextField("Port (optional)", text: $port, prompt: Text("22"))
                LabeledContent("Repository path") {
                    let suggestions = suggestions
                    VStack(alignment: .leading, spacing: 4) {
                        CompletingTextField(text: $path, isFocused: $pathFocused, label: "Repository path",
                                            placeholder: "/home/user/project or ~/project", onKey: handleKey)
                        if !suggestionsHidden && pathFocused && !suggestions.isEmpty { suggestionList(suggestions) }
                        if let listingNote { Text(listingNote).font(.caption).foregroundStyle(Color.quiet) }
                    }
                }
            }
            Text("Connecting must already work in Terminal without a password. Add each repository on its own.")
                .font(.caption).foregroundStyle(Color.quiet)
            if let error { ProblemLabel(text: error) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Add" : "Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || path.isEmpty)
            }
        }
        .padding(24).frame(width: 480)
        // Only while editing the path, so typing the host does not connect to partial host names.
        .task(id: pathFocused ? listingKey : nil) { await loadListing() }
        .onChange(of: pathFocused) { if !pathFocused { unreachableHosts = [] } }
        // Switching apps, for example to load a key, does not end editing.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            unreachableHosts = []
        }
        .onChange(of: path) { highlighted = 0; suggestionsHidden = false; choseWithArrows = false }
    }

    private var listingKey: ListingKey? {
        guard let query = RemotePathCompletion.query(for: path) else { return nil }
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPort.isEmpty || Int(trimmedPort) != nil else { return nil }
        return ListingKey(host: host.trimmingCharacters(in: .whitespacesAndNewlines), port: Int(trimmedPort),
                          directory: query.directory)
    }

    /// Adding stays possible: the host may only be offline now.
    private var listingNote: String? {
        guard let key = listingKey, !key.host.isEmpty, listings[key] == nil else { return nil }
        if key == failedListing || unreachableHosts.contains(key.wholeHost) { return "Could not list folders on \(key.host). Check the host, or add the path anyway." }
        return pathFocused ? "Looking for folders on \(key.host)…" : nil
    }

    private var suggestions: [String] {
        guard let key = listingKey, let names = listings[key], let query = RemotePathCompletion.query(for: path) else { return [] }
        return Array(RemotePathCompletion.matches(names, prefix: query.prefix).prefix(200))
    }

    private func suggestionList(_ suggestions: [String]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(suggestions.enumerated()), id: \.element) { index, name in
                        Button { accept(name) } label: {
                            Label(name, systemImage: "folder")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .foregroundStyle(index == highlighted ? Color.white : Color.primary)
                                .background(index == highlighted ? Color.accentColor : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 4))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).id(name)
                    }
                }.padding(4)
            }
            .frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true)
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            .onChange(of: highlighted) { if suggestions.indices.contains(highlighted) { proxy.scrollTo(suggestions[highlighted]) } }
        }
    }

    private func handleKey(_ key: CompletingTextField.Key) -> Bool {
        let current = suggestions
        guard !suggestionsHidden, !current.isEmpty else { return false }
        switch key {
        case .tab:
            // Without a started name or an arrow key, Tab means "next field", not "take the first folder".
            guard choseWithArrows || RemotePathCompletion.query(for: path)?.prefix.isEmpty == false else { return false }
            accept(current[min(highlighted, current.count - 1)])
        case .enter:
            // Return adds the repository unless the arrow keys picked a folder.
            guard choseWithArrows else { return false }
            accept(current[min(highlighted, current.count - 1)])
        case .down: moveHighlight(to: min(highlighted + 1, current.count - 1), in: current)
        case .up: moveHighlight(to: max(highlighted - 1, 0), in: current)
        case .escape: suggestionsHidden = true
        }
        return true
    }

    private func moveHighlight(to index: Int, in names: [String]) {
        highlighted = index
        choseWithArrows = true
        AccessibilityNotification.Announcement(names[index]).post()
    }

    private func accept(_ name: String) {
        guard let query = RemotePathCompletion.query(for: path) else { return }
        path = RemotePathCompletion.completing(query, with: name)
    }

    private func loadListing() async {
        guard pathFocused, let key = listingKey, listings[key] == nil else { return }
        // Wait for typing to pause before connecting; a newer key cancels this task.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        // Checked after the pause: the failure of an earlier folder may have arrived meanwhile.
        guard !unreachableHosts.contains(key.wholeHost) else { failedListing = key; return }
        let listing = await lister.folders(host: key.host, port: key.port, directory: key.directory)
        // Results are kept per directory, so one that arrives after more typing is still right.
        switch listing {
        case .folders(let names): listings[key] = names
        case .failed: if !Task.isCancelled { failedListing = key }
        case .unreachable:
            // Keeps the note visible while the host or port is corrected.
            if !Task.isCancelled { failedListing = key }
            if pathFocused { unreachableHosts.insert(key.wholeHost) }
        }
    }

    private func save() {
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPort.isEmpty && Int(trimmedPort) == nil {
            error = "Port must be a number between 1 and 65535."
            return
        }
        let source = RemoteRepoSource(id: editing?.id ?? UUID(), host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                      port: Int(trimmedPort), path: path)
        do {
            if editing == nil { try model.addRemote(source) } else { try model.updateRemote(source) }
            dismiss()
        }
        catch { self.error = error.localizedDescription }
    }
}
