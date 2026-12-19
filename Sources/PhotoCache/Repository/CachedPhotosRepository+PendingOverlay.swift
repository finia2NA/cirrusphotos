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
            for album in pending.additions.keys {
                continuation.yield(PhotoItemChange(items: [:], scope: album.contentScope, membershipChanged: true))
            }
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
        for var change in authoritative {
            change.settled = true
            publishItemChange(change)
        }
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

    /// The page with expected item fields and, unless `removals` is false, pending removals
    /// applied. A page that lost slots is unverified.
    func applyingPendingOverlay(_ page: PhotoPageSnapshot, collection: PhotoCollectionDescriptor,
                                since start: UInt64? = nil, removals: Bool = true) -> PhotoPageSnapshot {
        var page = page
        if removals, let removed = pending.removals[collection]?[page.address.day],
           page.slots.contains(where: { removed.contains($0.itemID) }) {
            page = PhotoPageSnapshot(address: page.address, membershipRevision: page.membershipRevision, membershipVerified: false,
                                     slots: page.slots.filter { !removed.contains($0.itemID) }
                                         .map { PhotoItemSlot(itemID: $0.itemID, item: $0.item, verified: false) })
        }
        guard let scope = pendingScope(for: collection) else { return page }
        return PhotoPageSnapshot(address: page.address, membershipRevision: page.membershipRevision,
                                 membershipVerified: page.membershipVerified,
                                 slots: page.slots.map { slot in
                                     guard let item = slot.item,
                                           let fields = pending.fields(PhotoItemIdentity(scope: scope, itemID: slot.itemID), since: start) else { return slot }
                                     return PhotoItemSlot(itemID: slot.itemID, item: fields.applied(to: item), verified: slot.verified)
                                 })
    }

    /// Whether a day of `collection` waits for the read-back of a pending removal. Its page is
    /// not read from the NAS meanwhile; the settle invalidates the day.
    func hasPendingRemovals(_ collection: PhotoCollectionDescriptor, day: CaptureDay) -> Bool {
        pending.removals[collection]?[day]?.isEmpty == false
    }

    /// Records items a confirmed add put into `album`, under each scope the selection names them in.
    func setPendingAdditions(_ ids: Set<Int64>, scopes: [PhotoContentScope], album: PhotoCollectionDescriptor) {
        guard !ids.isEmpty, !scopes.isEmpty else { return }
        for scope in scopes { pending.additions[album, default: [:]][scope, default: []].formUnion(ids) }
        publishItemChange(PhotoItemChange(items: [:], scope: album.contentScope, membershipChanged: true))
    }

    /// Ends the expected membership of `ids` (every ID when nil) in `album`.
    func settlePendingAdditions(_ ids: Set<Int64>?, album: PhotoCollectionDescriptor) {
        guard var scopes = pending.additions[album] else { return }
        if let ids {
            for scope in Array(scopes.keys) {
                let rest = scopes[scope]!.subtracting(ids)
                scopes[scope] = rest.isEmpty ? nil : rest
            }
        } else { scopes.removeAll() }
        guard scopes != pending.additions[album] else { return }
        pending.additions[album] = scopes.isEmpty ? nil : scopes
        publishItemChange(PhotoItemChange(items: [:], scope: album.contentScope, membershipChanged: true))
    }

    /// Every ID with an expected membership in `album`.
    func pendingAdditionIDs(_ album: PhotoCollectionDescriptor) -> Set<Int64> {
        pending.additions[album]?.values.reduce(into: Set<Int64>()) { $0.formUnion($1) } ?? []
    }

    /// Members a local write added to `album` (named in `scope`) or is removing from it.
    func pendingMembership(album: PhotoCollectionDescriptor, scope: PhotoContentScope) -> (added: Set<Int64>, removed: Set<Int64>) {
        let removed = pending.removals[album]?.values.reduce(into: Set<Int64>()) { $0.formUnion($1) } ?? []
        return (pending.additions[album]?[scope] ?? [], removed)
    }

    func hasTimelineRefreshObservers(_ collection: PhotoCollectionDescriptor) -> Bool {
        metadata.refreshObservers[collection]?.isEmpty == false
    }

    /// The stored snapshot with the pending removals of `collection` applied; nil when none applies.
    func pendingTimeline(_ catalog: CollectionDayCatalog, collection: PhotoCollectionDescriptor) -> TimelineSnapshot? {
        pending.adjusted(catalog, collection: collection).flatMap { try? CollectionDayPager.snapshot(catalog: $0) }
    }

    /// The days on which cached pages list `ids`, for each collection in `namespaces` that a
    /// timeline observer shows.
    func pendingRemovalCandidates(_ ids: [Int64], namespaces: [MetadataNamespace],
                                  where include: (PhotoCollectionDescriptor) -> Bool = { _ in true }) async -> [PhotoCollectionDescriptor: [CaptureDay: Set<Int64>]] {
        let observed = metadata.refreshObservers.keys.filter { hasTimelineRefreshObservers($0) && include($0) }
        guard metadata.initialized, !observed.isEmpty,
              let memberships = try? await store.metadataPageMemberships(namespaces: namespaces, ids: ids) else { return [:] }
        var result: [PhotoCollectionDescriptor: [CaptureDay: Set<Int64>]] = [:]
        for collection in observed where namespaces.contains(metadataNamespace(for: collection)) {
            if let days = memberships[collection.rawValue] { result[collection] = days }
        }
        return result
    }

    /// Takes the members out of their days at once: days of at most one page drop the slots and
    /// lower their counts in an unverified timeline. `metadata.latestTimelines` stays authoritative.
    func setPendingRemovals(_ removals: [PhotoCollectionDescriptor: [CaptureDay: Set<Int64>]]) async {
        for (collection, days) in removals {
            let key = CollectionKey(namespace: metadataNamespace(for: collection), collection: collection)
            guard let stored = try? await store.metadataCatalog(key)?.catalog else { continue }
            let counts = Dictionary(stored.days.map { ($0.day, $0.count) }, uniquingKeysWith: { first, _ in first })
            let eligible = days.filter { day, ids in
                guard let count = counts[day], count <= CollectionDayPager.capacity else { return false }
                return !ids.isEmpty && ids.count <= count
            }
            guard !eligible.isEmpty else { continue }
            for (day, ids) in eligible { pending.removals[collection, default: [:]][day, default: []].formUnion(ids) }
            if let snapshot = pendingTimeline(stored, collection: collection) {
                publishTimelineProjection(snapshot, collection: collection, verified: false)
            }
            publishMetadataInvalidation(collection: collection, days: Set(eligible.keys))
        }
    }

    /// Ends the removals of `ids` (every ID when nil) in `collections` (every collection when nil). A collection that had any
    /// gets its stored timeline again, unless `publishTimelines` is false because the caller
    /// publishes a verified one, and its days are invalidated, so items the read-back still
    /// finds reappear.
    func settlePendingRemovals(ids: Set<Int64>? = nil, collections: Set<PhotoCollectionDescriptor>? = nil,
                               publishTimelines: Bool = true) async {
        var touched: [PhotoCollectionDescriptor: Set<CaptureDay>] = [:]
        for (collection, days) in pending.removals where collections?.contains(collection) ?? true {
            for (day, removed) in days where ids.map({ !removed.isDisjoint(with: $0) }) ?? true {
                let rest = ids.map { removed.subtracting($0) } ?? []
                pending.removals[collection]?[day] = rest.isEmpty ? nil : rest
                touched[collection, default: []].insert(day)
            }
            if pending.removals[collection]?.isEmpty == true { pending.removals[collection] = nil }
        }
        for (collection, days) in touched {
            if publishTimelines {
                let key = CollectionKey(namespace: metadataNamespace(for: collection), collection: collection)
                if let stored = try? await store.metadataCatalog(key),
                   let snapshot = pendingTimeline(stored.catalog, collection: collection) ?? (try? CollectionDayPager.snapshot(catalog: stored.catalog)) {
                    publishTimelineProjection(snapshot, collection: collection,
                                              verified: pending.removals[collection] == nil && stored.validatedRun == runID)
                }
            }
            publishMetadataInvalidation(collection: collection, days: days)
        }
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
