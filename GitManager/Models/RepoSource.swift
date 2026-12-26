import Foundation
import Darwin

public struct LocalFolderSource: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var path: String

    public init(id: UUID = UUID(), path: String) {
        self.id = id
        self.path = path
    }
}

public struct RemoteRepoSource: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var host: String
    public var port: Int?
    public var path: String

    public init(id: UUID = UUID(), host: String, port: Int? = nil, path: String) {
        self.id = id
        self.host = host
        self.port = port
        self.path = Self.normalizedPath(path)
    }

    public var normalized: Self {
        Self(id: id, host: host, port: port, path: path)
    }

    public static func normalizedPath(_ path: String) -> String {
        let homeRelative = path == "~" || path.hasPrefix("~/")
        guard homeRelative || path.hasPrefix("/") else { return path }
        let suffix = homeRelative ? String(path.dropFirst()) : path
        var segments: [Substring] = []
        for segment in suffix.split(separator: "/") where segment != "." {
            if segment == ".." {
                if let last = segments.last, last != ".." { segments.removeLast() }
                else if homeRelative { segments.append(segment) }
            } else { segments.append(segment) }
        }
        let rest = segments.joined(separator: "/")
        return homeRelative ? (rest.isEmpty ? "~" : "~/" + rest) : "/" + rest
    }

    public func validate() throws {
        let hostParts = host.split(separator: "@", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@:[]")
        guard !host.isEmpty, !host.hasPrefix("-"), hostParts.count <= 2,
              hostParts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasPrefix("[-") }),
              host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw ValidationError.message("Enter a host name, user@host, or a name from your SSH config, without spaces. The port has its own field.")
        }
        // One colon is never an IPv6 address; SSH would look up a host with this whole name.
        let hostname = hostParts[hostParts.count - 1]
        guard hostname.contains("[") ? !hostname.contains("]:") : hostname.filter({ $0 == ":" }).count != 1 else {
            throw ValidationError.message("Enter the host without its port. The port has a field of its own.")
        }
        if let port, !(1...65535).contains(port) {
            throw ValidationError.message("Port must be between 1 and 65535.")
        }
        guard (path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")), !path.contains("\0"), !path.contains("\n"), !path.contains("\r") else {
            throw ValidationError.message("Enter the full path, starting with / or with ~/ for your home folder on that machine.")
        }
    }
}

enum ValidationError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}

public enum RepoSource: Codable, Hashable, Sendable, Identifiable {
    case local(LocalFolderSource)
    case remote(RemoteRepoSource)

    public var id: UUID {
        switch self {
        case .local(let source): source.id
        case .remote(let source): source.id
        }
    }
    public var title: String {
        switch self {
        case .local(let source): (source.path as NSString).lastPathComponent.displayText
        case .remote(let source): source.host
        }
    }
    /// The whole folder or SSH address, for lists the user checks before a decision.
    public var fullDescription: String {
        switch self {
        case .local(let source): source.path.displayText
        case .remote(let source): "\(source.host):\(source.path)".displayText + (source.port.map { " (SSH port \($0))" } ?? "")
        }
    }
}

public struct RepoLocation: Hashable, Sendable {
    public let source: RepoSource
    public let path: String

    public init(source: RepoSource, path: String) {
        switch source {
        case .local:
            self.source = source
            self.path = Self.canonicalLocalPath(path)
        case .remote(let remote):
            self.source = .remote(remote.normalized)
            self.path = RemoteRepoSource.normalizedPath(path)
        }
    }

    public static func canonicalLocalPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        // realpath also unifies macOS's /var and /private/var spellings.
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Like `canonicalLocalPath`, also for a folder that is gone: follows the parents and links that are still there.
    static func formerLocalPath(_ path: String, maximumLinks: Int = 32) -> String {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard parent != path, !parent.isEmpty else { return path }
        let realParent = formerLocalPath(parent, maximumLinks: maximumLinks) as NSString
        let candidate = realParent.appendingPathComponent((path as NSString).lastPathComponent)
        guard maximumLinks > 0, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) else { return candidate }
        return formerLocalPath(target.hasPrefix("/") ? target : realParent.appendingPathComponent(target), maximumLinks: maximumLinks - 1)
    }

    public var id: String {
        switch source {
        case .local: "local:\(path)"
        case .remote(let remote): "remote:\(remote.host.utf8.count):\(remote.host):\(remote.port.map(String.init) ?? "default"):\(path)"
        }
    }
    // Not URL(fileURLWithPath:): it looks the path up on disk, and a network disk that is gone
    // would freeze every view that shows a name.
    public var name: String { (path as NSString).lastPathComponent.displayText }
    public var displayPath: String {
        switch source {
        case .local: path.displayText
        case .remote(let remote): "\(remote.host)\(remote.port.map { ":\($0)" } ?? ""):\(path)".displayText
        }
    }
}
