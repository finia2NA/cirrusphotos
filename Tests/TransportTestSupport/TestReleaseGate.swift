import Foundation

/// Holds fake transport requests until a test releases their key. Waiting suspends instead of
/// polling, and a cancelled waiter throws `CancellationError` as a real transfer would.
public actor TestReleaseGate<Key: Hashable & Sendable> {
    private var released: Set<Key>
    private var waiters: [Key: [UUID: CheckedContinuation<Void, any Error>]] = [:]

    public init(released: Set<Key> = []) { self.released = released }

    /// Holds later requests for `key` again; requests already released stay released.
    public func block(_ key: Key) { released.remove(key) }

    public func release(_ key: Key) {
        released.insert(key)
        for waiter in (waiters.removeValue(forKey: key) ?? [:]).values { waiter.resume() }
    }

    public func wait(for key: Key) async throws {
        if released.contains(key) { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if released.contains(key) {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[key, default: [:]][id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(id, key: key) }
        }
    }

    private func cancel(_ id: UUID, key: Key) {
        waiters[key]?.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}
