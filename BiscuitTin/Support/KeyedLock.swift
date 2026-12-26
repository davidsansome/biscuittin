import Foundation

/// Lets one piece of work at a time run per key, in the order asked for. An actor alone does not
/// do this: another call can start whenever the first one awaits.
///
/// Not reentrant: work that takes the lock for a key it already holds never finishes.
actor KeyedLock {
    /// Present while a key is held; the waiters, oldest first.
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Waiting does not end early on cancellation; the work itself must check.
    func withLock<T: Sendable>(_ key: String, _ work: @Sendable () async throws -> T) async rethrows -> T {
        await acquire(key)
        defer { release(key) }
        return try await work()
    }

    private func acquire(_ key: String) async {
        guard waiters[key] != nil else {
            waiters[key] = []
            return
        }
        await withCheckedContinuation { waiters[key]?.append($0) }
    }

    /// Hands the key straight to the next waiter, so nobody can slip in between.
    private func release(_ key: String) {
        guard var queue = waiters[key], !queue.isEmpty else {
            waiters[key] = nil
            return
        }
        let next = queue.removeFirst()
        waiters[key] = queue
        next.resume()
    }
}
