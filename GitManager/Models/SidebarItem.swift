import Foundation

/// One row of the repository list, in display order.
public enum SidebarItem: Identifiable, Sendable {
    /// `attention` counts the repositories in the group, and below it, that need attention.
    case group(RepoGroupOutlineEntry, count: Int, attention: Int)
    case ungrouped(count: Int, attention: Int)
    case repository(RepoRecord, depth: Int, canMove: Moves)
    case empty(groupID: UUID?, depth: Int)
    case noMatches

    public struct Moves: Equatable, Sendable { public let up: Bool, down: Bool }

    public var id: String {
        switch self {
        case .group(let entry, _, _): "group:\(entry.id)"
        case .ungrouped: "ungrouped"
        case .repository(let repo, _, _): "repo:\(repo.id)"
        case .empty(let id, _): "empty:\(id?.uuidString ?? "ungrouped")"
        case .noMatches: "no-matches"
        }
    }
}
