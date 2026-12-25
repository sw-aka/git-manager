import Foundation
import Synchronization

public struct Store: Sendable {
    let directory: URL
    /// The file as this copy last read or wrote it, empty when there was none, nil before that.
    private let lastSeen = LastSeen()
    private final class LastSeen: Sendable { let data = Mutex<Data?>(nil) }
    var fileURL: URL { directory.appendingPathComponent("state.json") }

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else if let override = ProcessInfo.processInfo.environment["GIT_MANAGER_DATA_DIR"] {
            self.directory = URL(fileURLWithPath: override)
        } else {
            self.directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("GitManager", isDirectory: true)
        }
    }

    public func load() throws -> StoredState {
        guard let data = try readFile() else { return StoredState() }
        return try JSONDecoder().decode(StoredState.self, from: data)
    }
    // Only a decode failure is recoverable here. Read or rename failures leave
    // the existing file untouched, and AppModel disables persistence for them.
    func loadRecovering() throws -> (state: StoredState, notice: String?) {
        let contents = try readFile()
        lastSeen.data.withLock { $0 = contents ?? Data() }
        guard let data = contents else { return (StoredState(), nil) }
        do {
            let state = try JSONDecoder().decode(StoredState.self, from: data)
            // The groups are optional when loading, but the next save would erase unreadable ones.
            guard (try? JSONDecoder().decode(OrganizationOnly.self, from: data)) == nil else { return (state, nil) }
            let backup = unusedURL("state.corrupt")
            try FileManager.default.copyItem(at: fileURL, to: backup)
            // Saved without the unreadable part, or the next launch would make another copy.
            try? save(state)
            return (state, "Your groups and the order of the list could not be read and were reset. Your repositories are not affected. The old file was kept at \(backup.path).")
        } catch is DecodingError {
            let backup = unusedURL("state.corrupt")
            try FileManager.default.moveItem(at: fileURL, to: backup)
            return (StoredState(), "Your list of repositories could not be read, so Git Manager starts with an empty one. Your repositories are not affected. The old list was kept at \(backup.path).")
        }
    }

    /// Nil when there is no file. `fileExists` also says no for a folder that cannot be read,
    /// and the list would then look empty.
    private func readFile() throws -> Data? {
        do { return try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private struct OrganizationOnly: Decodable { let organization: RepoOrganization? }

    private func unusedURL(_ name: String) -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var backup = directory.appendingPathComponent("\(name)-\(timestamp).json")
        var suffix = 0
        while FileManager.default.fileExists(atPath: backup.path) {
            suffix += 1
            backup = directory.appendingPathComponent("\(name)-\(timestamp)-\(suffix).json")
        }
        return backup
    }

    public func save(_ state: StoredState) throws {
        // Protect a file that became unreadable or corrupt after initial loading too.
        if let current = try readFile() {
            _ = try JSONDecoder().decode(StoredState.self, from: current)
            // An older version without the lock, a disk that was connected later, or an edit by hand.
            if let seen = lastSeen.data.withLock({ $0 }), seen != current {
                throw ValidationError.message("The saved list was changed outside this copy of Git Manager, so it was not overwritten. Quit and open Git Manager to use it. To keep the list shown now, export the setup first.")
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: .atomic)
        lastSeen.data.withLock { $0 = data }
    }

    /// Keeps an exported setup that an import is about to replace. Importing that file undoes the import.
    func keepBeforeImport(_ setup: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(setup.utf8).write(to: unusedURL("setup-before-import"), options: .atomic)
    }
}
