import Foundation
import SynologyAPI

/// Expected results of local writes, shown until an authoritative read replaces them.
/// In memory only; never written to the cache.
struct PendingItemFields: Sendable {
    var favorite: Bool?
    var annotations: PhotoAnnotations?
    /// The `PhotoItem.rotated(_:)` projection.
    var rotated: PhotoItem?

    var isEmpty: Bool { favorite == nil && annotations == nil && rotated == nil }

    /// Fields set in `other` replace these.
    mutating func merge(_ other: PendingItemFields) {
        if let favorite = other.favorite { self.favorite = favorite }
        if let annotations = other.annotations { self.annotations = annotations }
        if let rotated = other.rotated { self.rotated = rotated }
    }

    mutating func clear(_ field: PendingField) {
        switch field {
        case .favorite: favorite = nil
        case .annotations: annotations = nil
        case .rotated: rotated = nil
        }
    }

    func applied(to item: PhotoItem) -> PhotoItem {
        var item = item
        if let rotated { item = item.withRotationMetadata(from: rotated) }
        if let annotations { item = item.withAnnotations(annotations) }
        if let favorite { item = item.withFavorite(favorite) }
        return item
    }
}

enum PendingField: Sendable { case favorite, annotations, rotated }

/// The IDs of pending removals by collection, readable outside the repository actor: a
/// projected timeline can reach the browser before the page it already lowered.
final class PendingRemovalIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [PhotoCollectionDescriptor: Set<Int64>] = [:]
    subscript(collection: PhotoCollectionDescriptor) -> Set<Int64> {
        lock.lock(); defer { lock.unlock() }
        return ids[collection] ?? []
    }
    func replace(_ removals: [PhotoCollectionDescriptor: [CaptureDay: Set<Int64>]]) {
        let value = removals.mapValues { $0.values.reduce(into: Set<Int64>()) { $0.formUnion($1) } }
        lock.lock(); ids = value; lock.unlock()
    }
}

/// The repository's single overlay of expected write results. It survives metadata resets,
/// because the writes owning its entries are still running; `stopAllWork()` clears it.
struct RepositoryPendingOverlay {
    var items: [PhotoItemIdentity: PendingItemFields] = [:]
    /// Members a confirmed removal, deletion or unfavorite takes out of a collection's days.
    /// Only days of at most one page are listed, so no later page shifts.
    var removals: [PhotoCollectionDescriptor: [CaptureDay: Set<Int64>]] = [:] {
        didSet { removalIDs.replace(removals) }
    }
    let removalIDs: PendingRemovalIDs
    /// Items a confirmed add put into an album, keyed by the scope the selection named them in.
    var additions: [PhotoCollectionDescriptor: [PhotoContentScope: Set<Int64>]] = [:]
    var observers: [UUID: AsyncStream<PhotoItemChange>.Continuation] = [:]
    /// Raised by every settle.
    var revision: UInt64 = 0
    /// Settled values kept for page reads that started before the settle, whose data may
    /// predate it. Dropped once no such read runs.
    var settled: [(revision: UInt64, fields: [PhotoItemIdentity: PendingItemFields])] = []
    /// Running page reads by the revision they started at.
    var reads: [UInt64: Int] = [:]

    init(removalIDs: PendingRemovalIDs) { self.removalIDs = removalIDs }

    mutating func endRead(_ start: UInt64) {
        if let count = reads[start], count > 1 { reads[start] = count - 1 } else { reads.removeValue(forKey: start) }
        guard let oldest = reads.keys.min() else { settled.removeAll(); return }
        settled.removeAll { $0.revision <= oldest }
    }

    /// The fields a read that started at `start` shows: later settles, then the expected values.
    func fields(_ identity: PhotoItemIdentity, since start: UInt64?) -> PendingItemFields? {
        var result: PendingItemFields?
        if let start {
            for entry in settled where entry.revision > start {
                if let value = entry.fields[identity] { result = result ?? PendingItemFields(); result!.merge(value) }
            }
        }
        if let value = items[identity] { result = result ?? PendingItemFields(); result!.merge(value) }
        return result
    }

    var isEmpty: Bool { items.isEmpty && settled.isEmpty }

    /// `catalog` with the pending removals of `collection` taken out; nil when none applies.
    func adjusted(_ catalog: CollectionDayCatalog, collection: PhotoCollectionDescriptor) -> CollectionDayCatalog? {
        guard let removed = removals[collection], !removed.isEmpty else { return nil }
        let days = catalog.days.compactMap { entry -> CollectionDayCount? in
            let count = entry.count - (removed[entry.day]?.count ?? 0)
            return count > 0 ? try? CollectionDayCount(day: entry.day, count: count) : nil
        }
        return try? CollectionDayCatalog(days: days, completeness: catalog.completeness)
    }

    mutating func clear() {
        items.removeAll()
        removals.removeAll()
        additions.removeAll()
        settled.removeAll()
    }
}
