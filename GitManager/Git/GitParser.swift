import Foundation

enum GitParser {
    static let maximumCommits = 20
    static let maximumTextLength = 500
    /// Git cannot store longer branch names. One from a host would stall the window, and must not be cut: Sync uses it.
    private static let maximumNameBytes = 4096

    static func status(_ output: String, truncated: Bool = false) -> RepoStatus {
        var status = RepoStatus()
        status.dirtyCountIsLowerBound = truncated
        // Compare bytes: a name that starts with a combining mark merges with the
        // space before it into one Character, and then "? " no longer matches.
        let bytes = output.utf8
        let nulDelimited = bytes.contains(0)
        var records = bytes.split(separator: nulDelimited ? 0 : UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        // Status uses -z. The final fragment can include a cut entry and the
        // capture marker; count only records with their original terminator.
        if truncated && !records.isEmpty { records.removeLast() }
        var skipRenamePath = false
        var hasAheadBehind = false
        for record in records {
            if skipRenamePath { skipRenamePath = false; continue }
            func value(_ prefix: String) -> String? {
                record.starts(with: prefix.utf8) ? String(decoding: record.dropFirst(prefix.utf8.count), as: UTF8.self) : nil
            }
            switch record.first {
            case UInt8(ascii: "#"):
                if let branch = value("# branch.head ") {
                    status.isLoaded = true
                    status.isDetached = branch == "(detached)"
                    status.branch = status.isDetached ? "No branch" : branch
                } else if let oid = value("# branch.oid ") {
                    status.isUnborn = oid == "(initial)"
                } else if let upstream = value("# branch.upstream ") {
                    status.upstream = upstream
                } else if let counts = value("# branch.ab ") {
                    hasAheadBehind = true
                    for count in counts.split(separator: " ") {
                        if count.first == "+" { status.ahead = Int(count.dropFirst()) ?? 0 }
                        if count.first == "-" { status.behind = Int(count.dropFirst()) ?? 0 }
                    }
                }
            case UInt8(ascii: "u"):
                status.dirtyCount += 1
                status.unmergedCount += 1
            case UInt8(ascii: "1"), UInt8(ascii: "?"):
                status.dirtyCount += 1
            case UInt8(ascii: "2"):
                status.dirtyCount += 1
                skipRenamePath = nulDelimited
            default:
                break
            }
        }
        if max(status.branch.utf8.count, status.upstream?.utf8.count ?? 0) > maximumNameBytes {
            var unusable = RepoStatus()
            unusable.dirtyCountIsLowerBound = truncated
            unusable.error = "The name of the branch, or of the remote branch it follows, is too long to be real."
            return unusable
        }
        status.upstreamGone = status.upstream != nil && !hasAheadBehind && !status.isUnborn
        return status
    }

    static func commits(_ output: String, unpushed: Set<String>) -> [Commit] {
        let formatter = ISO8601DateFormatter()
        // Every field ends with NUL, which no field can contain. The record separator
        // is not used to split: a commit subject may contain it.
        // A host can send more commits than it was asked for.
        let fields = output.utf8.split(separator: 0, maxSplits: 4 * maximumCommits, omittingEmptySubsequences: false)
        return stride(from: 0, to: fields.count - 3, by: 4).compactMap { start in
            func text(_ offset: Int) -> String { String(decoding: fields[start + offset], as: UTF8.self) }
            let separators: Set<UInt8> = [0x1e, 0x0a, 0x0d]
            let hash = String(decoding: fields[start].drop(while: separators.contains), as: UTF8.self)
            guard !hash.isEmpty, let date = formatter.date(from: text(3)) else { return nil }
            return Commit(hash: hash, subject: shortened(text(1)), author: shortened(text(2)), date: date, isUnpushed: unpushed.contains(hash))
        }
    }

    /// Counts scalars: a single Character can hold megabytes of combining marks.
    private static func shortened(_ text: String) -> String {
        let kept = text.unicodeScalars.prefix(maximumTextLength)
        return kept.endIndex == text.unicodeScalars.endIndex ? text : String(kept) + "…"
    }
}
