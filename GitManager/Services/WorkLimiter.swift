import Foundation

public actor WorkLimiter {
    private let limit: Int
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var waitingFirst: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int = 4) { self.limit = max(1, limit) }
    /// `first` is for work the user asked for: it does not wait behind automatic work that has not started.
    public func acquire(first: Bool = false) async {
        if active < limit { active += 1; return }
        await withCheckedContinuation { if first { waitingFirst.append($0) } else { waiting.append($0) } }
    }
    public func release() {
        if !waitingFirst.isEmpty { waitingFirst.removeFirst().resume() }
        else if waiting.isEmpty { active -= 1 }
        else { waiting.removeFirst().resume() }
    }
}
