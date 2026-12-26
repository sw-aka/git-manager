import Foundation
import Synchronization

/// Scans one local source without letting a disk that does not answer hold up the others.
enum LocalScan {
    enum Outcome: Sendable {
        case found([RepoLocation], [ScanIssue])
        /// Nothing is known; the repositories from the last scan stay listed.
        case noAnswer
    }

    // A system call on a dead network disk cannot be cancelled, so its thread stays blocked.
    // Remembering it keeps every later scan from blocking one more.
    private static let stuck = Mutex<Set<String>>([])
    // On a queue of its own: with enough blocked scans the shared one has no thread left for the limit.
    private static let limits = DispatchQueue(label: "GitManager.LocalScan.limits", qos: .utility)

    static func run(_ source: RepoSource, path: String, timeout: TimeInterval = 20,
                    scan: @escaping @Sendable (String) throws -> ScanResult = { try Scanner().scan(in: $0) }) async -> Outcome {
        guard !stuck.withLock({ $0.contains(path) }) else { return .noAnswer }
        return await withCheckedContinuation { continuation in
            let answered = OneAnswer(continuation)
            DispatchQueue.global(qos: .utility).async {
                let outcome: Outcome
                do {
                    let result = try scan(path)
                    outcome = .found(result.repositories.map { RepoLocation(source: source, path: $0) }, result.issues)
                } catch {
                    outcome = .found([], [ScanIssue(path: path, message: error.localizedDescription)])
                }
                // Answering and changing the set under one lock keeps a late scan and its timeout apart.
                stuck.withLock { if !answered.give(outcome) { $0.remove(path) } }
            }
            limits.asyncAfter(deadline: .now() + timeout) {
                stuck.withLock { if answered.give(.noAnswer) { $0.insert(path) } }
            }
        }
    }

    private final class OneAnswer: Sendable {
        private let continuation: Mutex<CheckedContinuation<Outcome, Never>?>
        init(_ continuation: CheckedContinuation<Outcome, Never>) { self.continuation = Mutex(continuation) }
        /// Returns false when an answer was given before.
        func give(_ outcome: Outcome) -> Bool {
            let waiting = continuation.withLock { value in
                defer { value = nil }
                return value
            }
            waiting?.resume(returning: outcome)
            return waiting != nil
        }
    }
}
