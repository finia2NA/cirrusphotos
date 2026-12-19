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
/// the deletion failed or could not be confirmed. Every sent item in neither set is gone.
public struct ItemDeletionOutcome: Sendable {
    public let impact: ItemDeletionImpact
    /// Items the read-back still found on the NAS.
    public let remainingIDs: Set<Int64>
    /// Items the read-back could not check, which may be deleted.
    public let uncheckedIDs: Set<Int64>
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
        var hidden: Set<PhotoCollectionDescriptor> = []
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
            var removals = await pendingRemovalCandidates(ids, namespaces: namespaces, where: observed.contains)
            for (album, days) in removals where album.albumID != nil {
                let copies = await albumCopies(of: selection.itemsIncludingStackMembers, in: album)
                removals[album] = copies.isEmpty ? nil : days.mapValues { $0.intersection(copies) }
            }
            hidden = Set(removals.keys)
            await setPendingRemovals(removals)
        }
        let accepted = writeError == nil
        let reconciliation = Task {
            let outcome = await self.reconcileAfterDeletion(ids, space: space, affectedDays: affectedDays,
                                                            listingAlbums: listingAlbums, accepted: accepted)
            // Items the read-back still finds show again.
            await self.settlePendingRemovals(ids: Set(ids), collections: hidden)
            return outcome
        }
        let outcome = await reconciliation.value
        let impact = ItemDeletionImpact(space: space, albumIDs: listingAlbums.union(outcome.albums))
        let remaining = outcome.readBack.remaining.count, unchecked = outcome.readBack.unchecked.count
        return ItemDeletionOutcome(impact: impact, remainingIDs: Set(outcome.readBack.remaining),
                                   uncheckedIDs: Set(outcome.readBack.unchecked), result: Result {
            // Unchecked items may be deleted even when the write failed.
            guard unchecked == 0 else {
                if let writeError { RepositoryError.record(writeError, operation: "Deletion write") }
                throw RepositoryError.unconfirmed("Could not check whether \(unchecked) of \(ids.count) items were deleted."
                    + (remaining == 0 ? "" : " \(remaining) were not deleted."))
            }
            if let writeError { throw writeError }
            guard remaining == 0 else {
                throw RepositoryError.unavailable("\(remaining) of \(ids.count) items were not deleted. You may not have permission to delete them.")
            }
            return ids.count
        })
    }

    /// What the NAS answered about each sent item after the write.
    private struct DeletionReadBack {
        var confirmed: [Int64] = []
        var remaining: [Int64] = []
        var unchecked: [Int64] = []
    }

    private struct DeletionReconciliation {
        var readBack: DeletionReadBack
        /// Owned albums whose membership the reconciliation invalidated.
        var albums: Set<Int64> = []
    }

    /// The IDs under which `album` lists `items`. An album does not name its members' space, and
    /// another space's photo can have the same ID, so the cached copies must match the items.
    private func albumCopies(of items: [PhotoItem], in album: PhotoCollectionDescriptor) async -> Set<Int64> {
        var copies: Set<Int64> = []
        for start in stride(from: 0, to: items.count, by: 2000) {
            let chunk = items[start..<min(start + 2000, items.count)]
            guard let cached = try? await store.metadataDetails(metadataNamespace(for: album), ids: chunk.map(\.id), currentRun: runID) else { continue }
            for item in chunk {
                guard let copy = cached[item.id]?.item, let unit = item.additional?.thumbnail?.unitID,
                      copy.additional?.thumbnail?.unitID == unit, copy.filename == item.filename,
                      copy.time == item.time, copy.type == item.type else { continue }
                copies.insert(item.id)
            }
        }
        return copies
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
        var outcome = DeletionReconciliation(readBack: await readBackDeletion(ids, space: space))
        let confirmed = outcome.readBack.confirmed, unchecked = outcome.readBack.unchecked
        // The result describes the NAS, so a failure from here on is only logged. The cache is
        // invalidated even when the change feed cannot be read.
        do { try await reconcileMetadataSource(space: space, force: true) }
        catch { RepositoryError.record(error, operation: "Deletion change feed") }
        do {
            let namespace = metadataNamespace(for: space)
            let admission = try await store.metadataAdmission(namespace)
            let albums = try await store.invalidateMetadataAfterDeletion(namespace: namespace, deletedIDs: confirmed,
                                                                         uncheckedIDs: unchecked, affectedDays: affectedDays,
                                                                         admission: admission)
            // Mixed owned albums of a Shared Space deletion live in the Personal list.
            try await store.invalidateMetadataAlbumSummaries(personalMetadataNamespace,
                                                             admission: store.metadataAdmission(personalMetadataNamespace))
            outcome.albums = albums
            let reason = !accepted ? "write failed" : !unchecked.isEmpty ? "unconfirmed"
                : confirmed.count < ids.count ? "items remain" : "confirmed"
            SynologyDiagnostics.mutations.info("Deletion invalidation space=\(space.rawValue, privacy: .public) reason=\(reason, privacy: .public) deleted=\(confirmed.count, privacy: .public)/\(ids.count, privacy: .public) days=\(affectedDays.map { String($0.count) } ?? "all", privacy: .public) albums=\(albums.union(listingAlbums).count, privacy: .public)")
            publishMetadataInvalidation(space: space, days: affectedDays)
            for album in albums { publishMetadataInvalidation(collection: .album(album)) }
            await publishLocationChanges(space, items: [], deletedIDs: confirmed)
        } catch {
            RepositoryError.record(error, operation: "Deletion invalidation")
        }
        return outcome
    }

    /// Looks the items up in batches. A failed request ends the read-back, and only the items not
    /// yet answered stay unchecked.
    private func readBackDeletion(_ ids: [Int64], space: PhotoSpace) async -> DeletionReadBack {
        var result = DeletionReadBack()
        for start in stride(from: 0, to: ids.count, by: MetadataReadPlanner.lookupBatchSize) {
            let chunk = Array(ids[start..<min(start + MetadataReadPlanner.lookupBatchSize, ids.count)])
            do {
                let found = Set(try await client.items(ids: chunk, space: space).map(\.id))
                guard found.isSubset(of: chunk) else { throw SynologyAPIError.invalidResponse }
                result.remaining += chunk.filter(found.contains)
                result.confirmed += chunk.filter { !found.contains($0) }
            } catch {
                RepositoryError.record(error, operation: "Deletion read-back")
                result.unchecked = Array(ids[start...])
                break
            }
        }
        return result
    }
}
