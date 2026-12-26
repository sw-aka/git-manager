import Foundation

/// Folder suggestions for a remote repository path while it is typed.
public enum RemotePathCompletion {
    public struct Query: Hashable, Sendable {
        /// Typed text up to and including the last slash, for example `~/code/`.
        public let directory: String
        /// Typed text after the last slash, matched against folder names.
        public let prefix: String
    }

    /// Splits a typed absolute or home-relative path; nil when it cannot be listed.
    public static func query(for path: String) -> Query? {
        guard path.hasPrefix("/") || path.hasPrefix("~/"),
              !path.contains("\0"), !path.contains("\n"), !path.contains("\r"),
              let slash = path.lastIndex(of: "/") else { return nil }
        return Query(directory: String(path[...slash]), prefix: String(path[path.index(after: slash)...]))
    }

    /// Parses `find -print0` output of `./name` entries into sorted folder names. A host can send anything, so
    /// both the number and the length are limited; no file system allows names of more than 1,024 bytes.
    public static func parse(_ output: String) -> [String] {
        output.split(separator: "\0").lazy.compactMap { entry -> String? in
            guard entry.hasPrefix("./") else { return nil }
            let name = String(entry.dropFirst(2))
            guard !name.isEmpty, !name.contains("/"), !name.contains("\n"), !name.contains("\r"), name.utf8.count <= 1024 else { return nil }
            return name
        }.prefix(1000).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Names starting with the prefix, ignoring case; hidden folders only once the prefix starts with a dot.
    public static func matches(_ names: [String], prefix: String) -> [String] {
        names.filter { name in
            if name.hasPrefix(".") && !prefix.hasPrefix(".") { return false }
            return name.lowercased().hasPrefix(prefix.lowercased())
        }
    }

    /// The typed path after accepting a suggested folder.
    public static func completing(_ query: Query, with name: String) -> String {
        query.directory + name + "/"
    }
}

/// Lists the folders in a directory on an SSH host, with the same options as repository commands.
public struct RemoteDirectoryLister: Sendable {
    public enum Listing: Equatable, Sendable {
        case folders([String])
        /// The host answered, but this directory could not be listed.
        case failed
        /// SSH could not connect or sign in, so other directories on this host would fail too.
        case unreachable
        /// No answer in time: the host may be off, or only this directory lies on a disk that hangs.
        case timedOut
    }

    private let executor: ProcessExecutor

    public init() { executor = ProcessExecutor() }
    init(executor: ProcessExecutor) { self.executor = executor }

    private func runner(host: String, port: Int?, directory: String) throws -> SSHGitRunner {
        let source = RemoteRepoSource(host: host, port: port, path: directory)
        try source.validate()
        return SSHGitRunner(source: source, executor: executor)
    }

    func command(host: String, port: Int?, directory: String) throws -> CommandInvocation {
        // Start files of the login shell may print text first; the NUL keeps it apart from the first name.
        try runner(host: host, port: port, directory: directory).shellCommand(
            ["printf", "\\0"].map(SSHGitRunner.quote) + ["&&"] + ["find", "-L", ".", "-mindepth", "1", "-maxdepth", "1", "-type", "d", "-print0"].map(SSHGitRunner.quote))
    }

    /// Unreadable entries make `find` exit non-zero, so readable names are still returned then.
    public func folders(host: String, port: Int?, directory: String) async -> Listing {
        guard let runner = try? runner(host: host, port: port, directory: directory),
              let command = try? command(host: host, port: port, directory: directory) else { return .failed }
        let result = await runner.executor.run(command, timeout: 10)
        return Self.listing(from: result)
    }

    static func listing(from result: CommandResult) -> Listing {
        // ssh itself exits with 255.
        if result.timedOut { return .timedOut }
        if result.exitCode == 255 { return .unreachable }
        // A truncated listing may end inside a name; keep only complete entries.
        let output = result.truncated ? String(result.stdout[..<(result.stdout.lastIndex(of: "\0") ?? result.stdout.startIndex)]) : result.stdout
        let names = RemotePathCompletion.parse(output)
        return result.succeeded || !names.isEmpty ? .folders(names) : .failed
    }
}

/// The folder lists of one sheet, and the decision when a host may be asked for another one. Each attempt may
/// count as a failed sign-in and lock the user out, so a host gets one at a time until it has answered.
public struct RemoteFolderListings: Sendable {
    public struct Key: Hashable, Sendable {
        public let host: String, port: Int?, directory: String
        public init(host: String, port: Int?, directory: String) {
            self.host = host; self.port = port; self.directory = directory
        }
        fileprivate var wholeHost: Key { Key(host: host, port: port, directory: "") }
    }
    public private(set) var names: [Key: [String]] = [:]
    /// The last directory that could not be listed.
    private var failed: Key?
    private var connecting: Set<Key> = [], answered: Set<Key> = [], unreachable: Set<Key> = []

    public init() {}

    public func hasFailed(_ key: Key) -> Bool { key == failed || unreachable.contains(key.wholeHost) }

    /// Another attempt is running and the host has not answered yet; look again soon.
    public func mustWait(for key: Key) -> Bool {
        connecting.contains(key.wholeHost) && !answered.contains(key.wholeHost)
    }

    /// True when the host may be asked now; pass its answer to `finish`. False when it did not answer or
    /// refused before, until `retry`.
    public mutating func begin(_ key: Key) -> Bool {
        if unreachable.contains(key.wholeHost) { failed = key; return false }
        guard !mustWait(for: key) else { return false }
        connecting.insert(key.wholeHost)
        return true
    }

    /// `isCurrent`: this directory is still the typed one. `isEditing` is false once the user left the field,
    /// which allows a new attempt, so a late refusal must not forbid it again.
    public mutating func finish(_ key: Key, with listing: RemoteDirectoryLister.Listing, isCurrent: Bool, isEditing: Bool) {
        let host = key.wholeHost
        connecting.remove(host)
        switch listing {
        case .folders(let list):
            names[key] = list
            answered.insert(host)
            unreachable.remove(host)
            return
        case .failed: answered.insert(host)
        // A host that answered before is there, so only this directory hangs.
        case .timedOut where answered.contains(host): break
        case .timedOut, .unreachable:
            answered.remove(host)
            if isEditing { unreachable.insert(host) }
        }
        // Also keeps the note visible while the host or port is corrected.
        if isCurrent { failed = key }
    }

    public mutating func retry() { unreachable = [] }
}
