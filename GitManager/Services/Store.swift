import Foundation
import Synchronization

public struct Store: Sendable {
    let directory: URL
    /// The file as this copy last read or wrote it, empty when there was none, nil before that.
    private let lastSeen = LastSeen()
    private final class LastSeen: Sendable {
        let data = Mutex<Data?>(nil)
        let notice = Mutex<String?>(nil)
    }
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
            // Groups and settings are optional when loading, but the next save would erase unreadable ones.
            let lost = [(try? JSONDecoder().decode(OrganizationOnly.self, from: data)) == nil ? "Your groups and the order of the list" : nil,
                        (try? JSONDecoder().decode(SettingsOnly.self, from: data)) == nil ? "Some of your settings" : nil].compactMap { $0 }
            guard !lost.isEmpty else { return (state, nil) }
            let backup = unusedURL("state.corrupt")
            // Not a copy of the file: that would only copy a symbolic link.
            try data.write(to: backup, options: .withoutOverwriting)
            // Saved without the unreadable part, or the next launch would make another copy.
            try? save(state)
            return (state, "\(lost.joined(separator: ", and also ")) could not be read and were reset. Your repositories are not affected. The old file was kept at \(backup.path).")
        } catch is DecodingError {
            let backup = try setAside(data)
            // Behind a link the damaged file is still there.
            if isLink { try write(StoredState()) }
            return (StoredState(), "Your list of repositories could not be read, so Git Manager starts with an empty one. Your repositories are not affected. The old list was kept at \(backup.path).")
        }
    }

    /// Nil when there is no file. `fileExists` also says no for a folder that cannot be read,
    /// and the list would then look empty.
    private func readFile() throws -> Data? {
        do { return try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile {
            guard !isLink else {
                throw ValidationError.message("\(fileURL.path) is a link, and the file it leads to is missing. Connect its disk or put the file back.")
            }
            return nil
        }
    }

    private var isLink: Bool {
        var info = stat()
        return lstat(fileURL.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// Keeps a damaged file under another name. A link stays where it is and only its content is copied.
    private func setAside(_ data: Data) throws -> URL {
        let backup = unusedURL("state.corrupt")
        if isLink { try data.write(to: backup, options: .withoutOverwriting) }
        else { try FileManager.default.moveItem(at: fileURL, to: backup) }
        return backup
    }

    /// The newest file that was set aside because it could not be read.
    func newestDamagedFile() -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        // The names contain the time.
        return names.filter { $0.hasPrefix("state.corrupt-") }.max().map { directory.appendingPathComponent($0) }
    }

    /// Something the last save did that the user should know, once.
    func takeNotice() -> String? {
        lastSeen.notice.withLock { notice in
            defer { notice = nil }
            return notice
        }
    }

    private struct OrganizationOnly: Decodable { let organization: RepoOrganization? }
    private struct SettingsOnly: Decodable {
        struct Settings: Decodable {
            let fetchIntervalMinutes: Int?, fetchesAutomatically: Bool?, repositoryEditors: [String: RepositoryEditor]?
        }
        let settings: Settings?
    }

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
            let seen = lastSeen.data.withLock { $0 }
            do { _ = try JSONDecoder().decode(StoredState.self, from: current) }
            catch let error as DecodingError {
                // This copy knows the list that was there before, so only the damaged file must be kept.
                guard let seen, seen != current else { throw error }
                let backup = try setAside(current)
                lastSeen.notice.withLock {
                    $0 = "The saved list could not be read any more, so Git Manager saved the list shown now in its place. The unreadable file was kept at \(backup.path)."
                }
                return try write(state)
            }
            // An older version without the lock, a disk that was connected later, or an edit by hand.
            if let seen, seen != current {
                throw ValidationError.message("The saved list was changed outside this copy of Git Manager, so it was not overwritten. Quit and open Git Manager to use it. To keep the list shown now, export the setup first.")
            }
        }
        try write(state)
    }

    private func write(_ state: StoredState) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        // An atomic write replaces the file itself, so a link must be followed first.
        try data.write(to: fileURL.resolvingSymlinksInPath(), options: .atomic)
        lastSeen.data.withLock { $0 = data }
    }

    /// Keeps an exported setup that an import is about to replace. Importing that file undoes the import.
    func keepBeforeImport(_ setup: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = unusedURL("setup-before-import")
        try Data(setup.utf8).write(to: file, options: .atomic)
        return file
    }
}
