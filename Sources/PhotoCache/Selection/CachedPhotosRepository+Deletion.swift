import Foundation
import OSLog
import SynologyAPI

/// What a deletion that reached the NAS, or may have, can have changed: the collections of its
/// space and the owned albums whose cached pages listed a deleted item. Other collections keep
/// their content and validation.
public struct ItemDeletionImpact: Sendable, Equatable {
    public let space: PhotoSpace
    public let albumIDs: Set<Int64>

    public init(space: PhotoSpace, albumIDs: Set<Int64>) {
        self.space = space
        self.albumIDs = albumIDs
    }

    public func affects(_ collection: PhotoCollectionDescriptor) -> Bool {
        if let albumID = collection.albumID { return albumIDs.contains(albumID) }
        return collection.space == space
    }
}

/// A deletion that was sent: what it can have changed, and the number of deleted items or why
/// the deletion failed or could not be confirmed.
public struct ItemDeletionOutcome: Sendable {
    public let impact: ItemDeletionImpact
    public let result: Result<Int, any Error>
}

extension CachedPhotosRepository {
    private static let deletionChunkSize = 500

    /// Permanently deletes the selected library items. The task status the NAS
    /// reports does not identify which items were deleted, so presence is read
    /// back afterwards. Failed and uncertain writes run the same invalidation,
    /// because a request may have reached the NAS; their error is in the outcome's
    /// result. Throws only when nothing was sent.
    public func deleteItems(_ selection: ResolvedPhotoSelection) async throws -> ItemDeletionOutcome {
        try claimMutation(.deletion, busy: "Another deletion is in progress.")
        defer { releaseMutation(.deletion) }
        let ids = selection.itemsIncludingStackMembers.map(\.id)
        let source = mediaCollection(for: selection.authority.originatingCollection)
        guard !ids.isEmpty, Set(ids).count == ids.count, source.incomingAlbumIdentity == nil else {
            throw RepositoryError.unavailable("The selected items cannot be deleted.")
        }
        try await initializeMetadataEngine()
        try await connect()
        let space = try await itemActionSpace(itemIDs: ids, collection: source)
        guard await verifySelectionFence(selection.authority, proofs: selection.proofs) else {
            throw RepositoryError.stale("The selected items could not be verified. Try again.")
        }
        try Task.checkCancellation()
        let affectedDays = await deletionAffectedDays(selection.itemsIncludingStackMembers, space: space)
        // Read before the write: reconciling the space's change feed can reread album pages first.
        let listingAlbums = (try? await store.metadataAlbumsListing(account: namespace, ids: ids)) ?? []
        var writeError: (any Error)?
        do {
            for start in stride(from: 0, to: ids.count, by: Self.deletionChunkSize) {
                try await client.deleteItems(Array(ids[start..<min(start + Self.deletionChunkSize, ids.count)]), space: space)
            }
        } catch { writeError = error }
        if writeError == nil {
            // Every chunk was accepted: take the items out of the shown collections until the read-back.
            let spaceNamespace = metadataNamespace(for: space)
            let observed = metadata.refreshObservers.keys.filter { !$0.isSessionDerived && ($0.albumID != nil || metadataNamespace(for: $0) == spaceNamespace) }
            let namespaces = Array(Set(observed.map { metadataNamespace(for: $0) }))
            await setPendingRemovals(await pendingRemovalCandidates(ids, namespaces: namespaces, where: observed.contains))
        }
        let accepted = writeError == nil
        let reconciliation = Task {
            let outcome = await self.reconcileAfterDeletion(ids, space: space, affectedDays: affectedDays,
                                                            listingAlbums: listingAlbums, accepted: accepted)
            // Items the read-back still finds show again.
            await self.settlePendingRemovals(ids: Set(ids))
            return outcome
        }
        let outcome = await reconciliation.value
        let impact = ItemDeletionImpact(space: space, albumIDs: listingAlbums.union(outcome.albums))
        return ItemDeletionOutcome(impact: impact, result: Result {
            if let writeError { throw writeError }
            if let failure = outcome.failure { throw failure }
            guard let remaining = outcome.remaining else {
                throw RepositoryError.unconfirmed("Deletion could not be confirmed. Reload before trying again.")
            }
            guard remaining.isEmpty else {
                throw RepositoryError.unconfirmed("\(remaining.count) of \(ids.count) items were not deleted. You may not have permission to delete them.")
            }
            return ids.count
        })
    }

    private struct DeletionReconciliation {
        var remaining: [Int64]?
        var failure: (any Error)?
        /// Owned albums whose membership the reconciliation invalidated.
        var albums: Set<Int64> = []
    }

    /// Days that can list the items in any collection of the space: their stored and
    /// selected capture days plus the days of cached pages listing them. Nil (every day)
    /// when a lookup fails.
    private func deletionAffectedDays(_ items: [PhotoItem], space: PhotoSpace) async -> Set<CaptureDay>? {
        let namespace = metadataNamespace(for: space)
        var days: Set<CaptureDay> = []
        do {
            for item in items { days.insert(try CaptureDay(time: item.time)) }
            let ids = items.map(\.id)
            for start in stride(from: 0, to: ids.count, by: 2000) {
                let chunk = Array(ids[start..<min(start + 2000, ids.count)])
                for stored in try await store.metadataItemTimes(namespace, ids: chunk) { days.insert(try CaptureDay(time: stored.time)) }
                for referenced in try await store.metadataReferencedDays(namespace, ids: chunk).values { days.formUnion(referenced) }
            }
        } catch { return nil }
        return days
    }

    private func reconcileAfterDeletion(_ ids: [Int64], space: PhotoSpace, affectedDays: Set<CaptureDay>?,
                                        listingAlbums: Set<Int64>, accepted: Bool) async -> DeletionReconciliation {
        var outcome = DeletionReconciliation()
        do { outcome.remaining = try await presentItemIDs(ids, space: space) }
        catch { outcome.failure = error }
        let confirmed = outcome.remaining.map { Set(ids).subtracting($0).sorted() } ?? []
        do {
            try await reconcileMetadataSource(space: space, force: true)
            let namespace = metadataNamespace(for: space)
            let admission = try await store.metadataAdmission(namespace)
            let albums = try await store.invalidateMetadataAfterDeletion(namespace: namespace, deletedIDs: confirmed,
                                                                         affectedDays: affectedDays, admission: admission)
            // Mixed owned albums of a Shared Space deletion live in the Personal list.
            try await store.invalidateMetadataAlbumSummaries(personalMetadataNamespace,
                                                             admission: store.metadataAdmission(personalMetadataNamespace))
            outcome.albums = albums
            let reason = !accepted ? "write failed" : outcome.remaining == nil ? "unconfirmed"
                : confirmed.count < ids.count ? "items remain" : "confirmed"
            SynologyDiagnostics.mutations.info("Deletion invalidation space=\(space.rawValue, privacy: .public) reason=\(reason, privacy: .public) deleted=\(confirmed.count, privacy: .public)/\(ids.count, privacy: .public) days=\(affectedDays.map { String($0.count) } ?? "all", privacy: .public) albums=\(albums.union(listingAlbums).count, privacy: .public)")
            publishMetadataInvalidation(space: space, days: affectedDays)
            for album in albums { publishMetadataInvalidation(collection: .album(album)) }
            await publishLocationChanges(space, items: [], deletedIDs: confirmed)
        } catch {
            SynologyDiagnostics.mutations.info("Deletion invalidation space=\(space.rawValue, privacy: .public) failed: \(error.logSummary, privacy: .public)")
            if outcome.failure == nil { outcome.failure = error }
        }
        return outcome
    }

    private func presentItemIDs(_ ids: [Int64], space: PhotoSpace) async throws -> [Int64] {
        var present: [Int64] = []
        for start in stride(from: 0, to: ids.count, by: MetadataReadPlanner.lookupBatchSize) {
            let chunk = Array(ids[start..<min(start + MetadataReadPlanner.lookupBatchSize, ids.count)])
            let found = try await client.items(ids: chunk, space: space)
            guard Set(found.map(\.id)).isSubset(of: Set(chunk)) else { throw SynologyAPIError.invalidResponse }
            present.append(contentsOf: found.map(\.id))
        }
        return present
    }
}
