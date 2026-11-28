import Foundation
import SynologyAPI

/// The only code that reads or changes `pending`: expected results of local writes, applied to
/// every page read and announced on one stream until an authoritative read settles them.
extension CachedPhotosRepository {
    /// Item changes caused by local writes: expected values while a write runs, then the
    /// authoritative or restored values. A new subscriber first receives the expected values
    /// still pending, one change per scope.
    public func photoItemChanges() -> AsyncStream<PhotoItemChange> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            pending.observers[id] = continuation
            for change in Self.itemChanges(pending.items) { continuation.yield(change) }
            continuation.onTermination = { @Sendable _ in
                Task { await self.removePendingObserver(id) }
            }
        }
    }

    /// Merges expected fields and announces them, one change per scope.
    func setPending(_ fields: [PhotoItemIdentity: PendingItemFields]) {
        guard !fields.isEmpty else { return }
        for (identity, value) in fields { pending.items[identity, default: PendingItemFields()].merge(value) }
        for change in Self.itemChanges(fields) { publishItemChange(change) }
    }

    /// Clears `field` of these entries and announces `authoritative`: the confirmed values, or
    /// the previous ones for a rollback. Reads already running apply them too.
    func settlePending(_ ids: Set<PhotoItemIdentity>, field: PendingField, authoritative: [PhotoItemChange]) {
        for identity in ids {
            guard var fields = pending.items[identity] else { continue }
            fields.clear(field)
            pending.items[identity] = fields.isEmpty ? nil : fields
        }
        pending.revision &+= 1
        if !pending.reads.isEmpty {
            var fields: [PhotoItemIdentity: PendingItemFields] = [:]
            for change in authoritative {
                for (id, favorite) in change.favoriteValues { fields[PhotoItemIdentity(scope: change.scope, itemID: id), default: .init()].favorite = favorite }
                for (id, value) in change.annotations { fields[PhotoItemIdentity(scope: change.scope, itemID: id), default: .init()].annotations = value }
                for (id, item) in change.items { fields[PhotoItemIdentity(scope: change.scope, itemID: id), default: .init()].rotated = item }
            }
            if !fields.isEmpty { pending.settled.append((pending.revision, fields)) }
        }
        for change in authoritative { publishItemChange(change) }
    }

    func pendingFavorite(_ identity: PhotoItemIdentity) -> Bool? { pending.items[identity]?.favorite }

    func publishItemChange(_ change: PhotoItemChange) {
        for observer in pending.observers.values { observer.yield(change) }
    }

    func clearPendingOverlay() { pending.clear() }

    /// Registers a page read; its result passes `applyingPendingOverlay(_:collection:since:)`
    /// with the returned value, and `endPendingRead` follows in every outcome.
    func beginPendingRead() -> UInt64 {
        pending.reads[pending.revision, default: 0] += 1
        return pending.revision
    }

    func endPendingRead(_ start: UInt64) { pending.endRead(start) }

    func applyingPendingOverlay(_ page: PhotoPageSnapshot, collection: PhotoCollectionDescriptor,
                                since start: UInt64? = nil) -> PhotoPageSnapshot {
        guard let scope = pendingScope(for: collection) else { return page }
        return PhotoPageSnapshot(address: page.address, membershipRevision: page.membershipRevision,
                                 membershipVerified: page.membershipVerified,
                                 slots: page.slots.map { slot in
                                     guard let item = slot.item,
                                           let fields = pending.fields(PhotoItemIdentity(scope: scope, itemID: slot.itemID), since: start) else { return slot }
                                     return PhotoItemSlot(itemID: slot.itemID, item: fields.applied(to: item), verified: slot.verified)
                                 })
    }

    func applyingPendingOverlay(_ items: [PhotoItem], collection: PhotoCollectionDescriptor, since start: UInt64? = nil) -> [PhotoItem] {
        guard let scope = pendingScope(for: collection) else { return items }
        return items.map { item in pending.fields(PhotoItemIdentity(scope: scope, itemID: item.id), since: start)?.applied(to: item) ?? item }
    }

    private func pendingScope(for collection: PhotoCollectionDescriptor) -> PhotoContentScope? {
        guard !pending.isEmpty else { return nil }
        let source = mediaCollection(for: collection)
        guard !source.isSessionDerived else { return nil }
        return source.contentScope
    }

    static func itemChanges(_ fields: [PhotoItemIdentity: PendingItemFields]) -> [PhotoItemChange] {
        Dictionary(grouping: fields, by: \.key.scope).map { scope, entries in
            var favorites: [Int64: Bool] = [:]
            var annotations: [Int64: PhotoAnnotations] = [:]
            var rotated: [Int64: PhotoItem] = [:]
            var turns: [Int64: Int] = [:]
            for (identity, value) in entries {
                if let favorite = value.favorite { favorites[identity.itemID] = favorite }
                if let annotation = value.annotations { annotations[identity.itemID] = annotation }
                if let item = value.rotated {
                    rotated[identity.itemID] = item
                    turns[identity.itemID] = item.pendingRotationQuarterTurns
                }
            }
            return PhotoItemChange(items: rotated, quarterTurns: turns, favoriteValues: favorites,
                                   annotations: annotations, scope: scope)
        }
    }

    private func removePendingObserver(_ id: UUID) { pending.observers.removeValue(forKey: id) }
}
