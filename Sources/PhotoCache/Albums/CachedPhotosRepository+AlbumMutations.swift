import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    public func createEmptyAlbum(name: String) async throws -> AlbumSummary {
        try await createAlbum(name: name, itemIDs: [])
    }

    public func deleteAlbum(id: Int64) async throws {
        try await performAlbumMutation(albumID: id, deleting: true) { repository in
            let user = try await repository.client.currentPhotosUserID()
            let album = try await repository.client.album(id: id)
            guard album.type == "normal", album.ownerUserID == user else {
                throw RepositoryError.unavailable("Only the owner can delete a normal album.")
            }
            try await repository.client.deleteAlbum(id: id)
        }
    }

    public func renameAlbum(id: Int64, name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepositoryError.invalidInput("Enter an album name.") }
        try await performAlbumMutation(albumID: id) { repository in
            let user = try await repository.client.currentPhotosUserID()
            let album = try await repository.client.album(id: id)
            guard album.type == "normal", album.ownerUserID == user else {
                throw RepositoryError.unavailable("Only the owner can rename a normal album.")
            }
            try await repository.client.renameAlbum(id: id, name: trimmed)
            guard try await repository.client.album(id: id).name == trimmed else {
                throw RepositoryError.unconfirmed("The server did not confirm the album name.")
            }
        }
    }

    func createAlbum(name: String, itemIDs: [Int64]) async throws -> AlbumSummary {
        try await performAlbumMutation(albumID: nil) { repository in
            try await repository.client.createAlbum(name: name, itemIDs: itemIDs)
        }
    }

    func addItems(_ itemIDs: [Int64], toAlbum id: Int64) async throws {
        guard !itemIDs.isEmpty else { return }
        try await performAlbumMutation(albumID: id) { repository in
            try await repository.client.addItems(itemIDs, toAlbum: id)
        }
    }

    func removeItems(_ itemIDs: [Int64], fromAlbum id: Int64) async throws {
        guard !itemIDs.isEmpty else { return }
        try await performAlbumMutation(albumID: id) { repository in
            try await repository.client.removeItems(itemIDs, fromAlbum: id)
            await repository.showAlbumRemoval(itemIDs, albumID: id)
        }
        try await confirmAlbumRemoval(itemIDs, albumID: id)
    }

    public func createAlbum(name: String, selection: ResolvedPhotoSelection) async throws -> AlbumSummary {
        try await performAlbumMutation(albumID: nil, selection: selection) { repository in
            try await repository.client.createAlbum(name: name, itemIDs: selection.itemsIncludingStackMembers.map(\.id))
        }
    }

    public func addItems(_ selection: ResolvedPhotoSelection, toAlbum id: Int64) async throws {
        try await performAlbumMutation(albumID: id, selection: selection, readDays: Self.captureDays(selection)) { repository in
            try await repository.client.addItems(selection.itemsIncludingStackMembers.map(\.id), toAlbum: id)
        }
    }

    /// Compare against a verified destination before adding, including videos.
    /// Items of either space are accepted; the NAS resolves them by ID alone.
    public func addMissingItems(_ selection: ResolvedPhotoSelection, toAlbum id: Int64) async throws {
        let source = mediaCollection(for: selection.authority.originatingCollection)
        let sourceSpace = source.albumID != nil ? try await albumItemSpace(itemIDs: selection.itemsIncludingStackMembers.map(\.id), collection: source) : source.contentScope.space
        guard source.incomingAlbumIdentity == nil else {
            throw RepositoryError.unavailable("Items of incoming albums cannot be added to albums.")
        }
        let collection = PhotoCollectionDescriptor.album(id)
        let timeline = try await verifiedTimelineSnapshot(collection: collection)
        let index = LibraryIndex(snapshot: timeline)
        guard let authority = selectionAuthority(collection: collection, snapshot: timeline) else {
            throw RepositoryError.stale("The destination album could not be verified. Try again.")
        }
        // The scan normally leaves every day's verified membership stored, so the members are
        // known without a page read; adding a member again keeps one copy, so the fence then
        // relies on the destination's fingerprint. When stored pages are missing or unverified,
        // resolve the whole destination and fence on its page proofs.
        var existing: Set<Int64>
        var destinationProofs: [SelectionMembershipProof] = []
        let key = CollectionKey(namespace: metadataNamespace(for: collection), collection: collection)
        if let members = try? await store.metadataVerifiedMemberIDs(key, ids: selection.itemsIncludingStackMembers.map(\.id), currentRun: runID) {
            existing = members
        } else if index.totalCount > 0 {
            let snapshot = PhotoSelectionSnapshot(collection: collection, timeline: timeline,
                timelineFingerprint: index.fingerprint, selectedOrdinals: IndexSet(integersIn: 0..<index.totalCount),
                knownItemIDsByOrdinal: [:], authority: authority)
            guard let resolved = await SelectionItemResolver(repository: self).resolveWithReceipt(snapshot) else {
                throw RepositoryError.stale("The destination album could not be verified. Try again.")
            }
            existing = Set(resolved.items.map(\.id))
            destinationProofs = resolved.proofs
        } else {
            existing = []
        }
        let overlapping = existing.intersection(selection.itemsIncludingStackMembers.map(\.id))
        if !overlapping.isEmpty {
            // A numeric member ID in a mixed album cannot skip an add from a
            // different space. Resolve the overlapping destination identities.
            let destinationSpace = try await albumItemSpace(itemIDs: Array(overlapping).sorted(), collection: collection)
            if destinationSpace != sourceSpace { existing.subtract(overlapping) }
        }
        let missing = selection.itemsIncludingStackMembers.map(\.id).filter { !existing.contains($0) }
        guard !missing.isEmpty else {
            guard await verifySelectionFences(selection.authority, proofs: selection.proofs,
                                              authority, proofs: destinationProofs) else {
                throw RepositoryError.stale("Album membership changed. Try again.")
            }
            return
        }
        // The selection names album items in the album's scope and in their space.
        let scopes: [PhotoContentScope] = [source.contentScope] + (source.albumID != nil ? [sourceSpace.map { .space($0) }].compactMap { $0 } : [])
        let selected = Set(selection.itemsIncludingStackMembers.map(\.id))
        try await performAlbumMutation(albumID: id, selection: selection, destinationAuthority: authority,
                                       destinationProofs: destinationProofs, readDays: Self.captureDays(selection)) { repository in
            try await repository.client.addItems(missing, toAlbum: id)
            // The whole selection is in the album now, including the items that already were.
            repository.setPendingAdditions(selected, scopes: scopes, album: collection)
        }
    }

    public func removeItems(_ selection: ResolvedPhotoSelection, fromAlbum id: Int64) async throws {
        try await performAlbumMutation(albumID: id, selection: selection) { repository in
            try await repository.client.removeItems(selection.itemsIncludingStackMembers.map(\.id), fromAlbum: id)
            await repository.showAlbumRemoval(selection.itemsIncludingStackMembers.map(\.id), albumID: id)
        }
        try await confirmAlbumRemoval(selection.itemsIncludingStackMembers.map(\.id), albumID: id)
    }

    /// Reports items the read-back still lists. Only verified pages count, because a cached page
    /// that a shrunken day no longer has can still name a removed item.
    private func confirmAlbumRemoval(_ ids: [Int64], albumID: Int64) async throws {
        let collection = PhotoCollectionDescriptor.album(albumID)
        let key = CollectionKey(namespace: metadataNamespace(for: collection), collection: collection)
        guard let listed = try? await store.metadataVerifiedMemberIDs(key, ids: ids, currentRun: runID), !listed.isEmpty else { return }
        throw RepositoryError.unconfirmed("The album still lists \(listed.count) of \(ids.count) selected items.")
    }

    /// Takes the removed items out of the album's cached days until the read-back.
    private func showAlbumRemoval(_ ids: [Int64], albumID: Int64) async {
        let collection = PhotoCollectionDescriptor.album(albumID)
        await setPendingRemovals(await pendingRemovalCandidates(ids, namespaces: [metadataNamespace(for: collection)],
                                                                where: { $0 == collection }))
    }

    /// `readDays` names capture days whose album pages are read after the write, so the added
    /// items' album details are cached.
    func performAlbumMutation<Value: Sendable>(albumID: Int64?, selection: ResolvedPhotoSelection? = nil, destinationAuthority: PhotoSelectionAuthority? = nil, destinationProofs: [SelectionMembershipProof] = [], deleting: Bool = false, readDays: Set<CaptureDay> = [], operation: @escaping @Sendable (isolated CachedPhotosRepository) async throws -> Value) async throws -> Value {
        try claimMutation(.album, busy: "Another album change is in progress. Try again.")
        metadata.albums.mutationID = albumID
        metadata.albums.mutationWriting = true
        defer { releaseMutation(.album); metadata.albums.mutationWriting = false; metadata.albums.mutationID = nil }
        try await initializeMetadataEngine()
        try await connect()
        try await reconcileMetadataSource()
        // Whether the stored album list was validated this run, before this write withdraws it.
        let listWasCurrent = (try? await store.metadataAlbumSummaries(personalMetadataNamespace))?.validatedRun == albumListValidationRun()
        // Complete all suspending preparation before the final selection fence.
        // Readers of the destination are already fenced by albumMutationWriting.
        metadata.albums.listEpoch &+= 1
        metadata.albums.listJob?.task.cancel()
        metadata.albums.listJob = nil
        let admission = try await store.metadataAdmission(personalMetadataNamespace)
        try await store.invalidateMetadataAlbumSummaries(personalMetadataNamespace, admission: admission)
        if let selection {
            let source = mediaCollection(for: selection.authority.originatingCollection)
            // A selection from either space may join an owned album. An album source
            // can mix spaces, so its members must resolve to exactly one.
            if source.albumID != nil { _ = try await albumItemSpace(itemIDs: selection.itemsIncludingStackMembers.map(\.id), collection: source) }
            guard source.incomingAlbumIdentity == nil,
                  !selection.itemsIncludingStackMembers.isEmpty,
                  await verifySelectionFence(selection.authority, proofs: selection.proofs) else {
                throw RepositoryError.stale("The selected items could not be verified. Try again.")
            }
        }
        if let destinationAuthority {
            guard let selection, await verifySelectionFences(selection.authority, proofs: selection.proofs,
                                                              destinationAuthority, proofs: destinationProofs) else {
                throw RepositoryError.stale("Album membership changed. Try again.")
            }
        }
        try Task.checkCancellation()
        // No suspension between the final fence and starting the request. Existing
        // destination work is superseded synchronously; disk invalidation follows
        // the request while destination readers remain fenced.
        invalidateAlbumMutationMemory(albumID: albumID)
        // Expected members of an earlier add whose pages were not read give way to this write.
        if let albumID { settlePendingAdditions(nil, album: .album(albumID)) }
        var result: Result<Value, Error>
        do {
            let value = try await operation(self)
            try Task.checkCancellation()
            result = .success(value)
        }
        catch { result = .failure(error) }
        // A request may have reached the NAS even when it fails or is cancelled.
        // Unstructured work is independent of the caller's cancellation and must
        // invalidate again before attempting authoritative reads.
        let invalidation = Task { try await self.invalidateAlbumMutationState(albumID: albumID) }
        do { try await invalidation.value }
        catch {
            if case .success = result { result = .failure(error) }
        }
        metadata.albums.mutationWriting = false
        let reconciliation = Task {
            try await self.reconcileAlbumMutation(albumID: albumID, deleting: deleting, listWasCurrent: listWasCurrent, readDays: readDays)
        }
        do { try await reconciliation.value }
        catch {
            if case .success = result { result = .failure(error) }
        }
        // A read-back that did not settle the removals ends them now; the items show again.
        if let albumID { await settlePendingRemovals(collections: [.album(albumID)]) }
        try Task.checkCancellation()
        return try result.get()
    }

    private func invalidateAlbumMutationMemory(albumID: Int64?) {
        guard let albumID else { return }
        let collection = PhotoCollectionDescriptor.album(albumID)
        metadata.mutationEpochs[collection, default: 0] &+= 1
        metadata.timelineJobs.removeValue(forKey: collection)?.task.cancel()
        metadata.collectionRecoveries.removeValue(forKey: collection)?.task.cancel()
        let filterIDs = metadata.sessions.libraryFilters.filter { $0.value.registration.sourceCollection == collection }.map(\.key)
        for id in filterIDs {
            if let state = metadata.sessions.libraryFilters.removeValue(forKey: id) {
                metadata.sessions.selectionRetentions.removeValue(forKey: state.registration.descriptor)
                metadata.sessions.deferredUnregisters.remove(state.registration.descriptor)
                metadata.latestTimelines.removeValue(forKey: state.registration.descriptor)
            }
        }
    }

    private func invalidateAlbumMutationState(albumID: Int64?) async throws {
        metadata.albums.listEpoch &+= 1
        metadata.albums.listJob?.task.cancel()
        metadata.albums.listJob = nil
        invalidateAlbumMutationMemory(albumID: albumID)
        if let albumID {
            let collection = PhotoCollectionDescriptor.album(albumID)
            let scopedNamespace = metadataNamespace(for: collection)
            let admission = try await store.metadataAdmission(scopedNamespace)
            try await store.invalidateMetadataCollection(CollectionKey(namespace: scopedNamespace, collection: collection), admission: admission)
            publishMetadataInvalidation(collection: collection)
        }
        let admission = try await store.metadataAdmission(personalMetadataNamespace)
        try await store.invalidateMetadataAlbumSummaries(personalMetadataNamespace, admission: admission)
    }

    /// Reads the album back after a write. For an existing album its fresh summary replaces the
    /// list row before the scan, so the scan records the new version; the whole list is read
    /// only when it was not validated this run or the row could not be patched. Creation and
    /// deletion always read the list: a new album has no ID until the write returns, and a
    /// deletion is confirmed by absence from a verified list.
    private func reconcileAlbumMutation(albumID: Int64?, deleting: Bool, listWasCurrent: Bool, readDays: Set<CaptureDay>) async throws {
        try await invalidateAlbumMutationState(albumID: albumID)
        var refreshError: (any Error)?
        var listPatched = false
        if let albumID, !deleting {
            let collection = PhotoCollectionDescriptor.album(albumID)
            do {
                let admission = try await store.metadataAdmission(personalMetadataNamespace)
                let summary = try await client.album(id: albumID)
                listPatched = await patchAlbumSummary(summary, validated: listWasCurrent, admission: admission)
            } catch { refreshError = error }
            do {
                // Reuse the normal catalog and identity-page acquisition path.
                let snapshot = try await verifiedTimelineSnapshot(collection: collection)
                await settlePendingRemovals(collections: [collection], publishTimelines: false)
                publishTimelineProjection(snapshot, collection: collection)
                // The scan lists every member, so expected members it does not list are dropped.
                let expected = pendingAdditionIDs(collection)
                if !expected.isEmpty {
                    let listed = (try? await store.metadataCachedMemberIDs(metadataNamespace(for: collection), collection: collection,
                                                                           ids: Array(expected))) ?? []
                    settlePendingAdditions(expected.subtracting(listed), album: collection)
                }
                let stored = await readAlbumPages(snapshot, collection: collection, days: readDays)
                // Members whose album page is stored are found from the cache from now on.
                settlePendingAdditions(stored, album: collection)
            } catch { if refreshError == nil { refreshError = error } }
        }
        if listPatched {
            if let refreshError { throw refreshError }
            return
        }
        var verified = false
        var failure: String?
        for await event in albums() {
            if case .value(let albums, true) = event {
                verified = true
                if deleting, let albumID, albums.contains(where: { $0.id == albumID }) {
                    refreshError = RepositoryError.unconfirmed("The server did not confirm album deletion.")
                }
            }
            if case .failure(let message) = event { failure = message.localizedDescription }
        }
        if !verified, refreshError == nil {
            refreshError = RepositoryError.unavailable("Album list refresh failed: \(failure ?? "The result was superseded.")")
        }
        if let refreshError { throw refreshError }
    }

    /// Replaces the album's stored list row with `summary`. Returns true only when the list was
    /// validated this run before the write and is validated again with the patched row.
    private func patchAlbumSummary(_ summary: AlbumSummary, validated: Bool, admission: MetadataStoreAdmission) async -> Bool {
        let validation = validated ? albumListValidationRun() : nil
        guard let list = try? await store.patchMetadataAlbumSummary(summary, namespace: personalMetadataNamespace,
                                                                    validatedRun: validation, admission: admission) else { return false }
        metadata.albums.listLatest = list
        return validation != nil && validation == albumListValidationRun()
    }

    /// Reads the album pages holding `days`, at most 20, so the added items' album details are
    /// cached and the containment hint finds them. A failed read leaves the result alone: the
    /// write succeeded and the scan confirmed membership.
    /// Returns the IDs listed on the pages that were read and verified.
    @discardableResult
    private func readAlbumPages(_ snapshot: TimelineSnapshot, collection: PhotoCollectionDescriptor, days: Set<CaptureDay>) async -> Set<Int64> {
        guard !days.isEmpty else { return [] }
        var stored = Set<Int64>()
        let sections = snapshot.sections.filter { section in
            section.list.contains { day in (try? CaptureDay(year: day.year, month: day.month, day: day.day)).map(days.contains) ?? false }
        }
        for section in sections.prefix(20) {
            for await event in page(section, collection: collection, priority: .visible) {
                if case .value(let page, true) = event { stored.formUnion(page.slots.map(\.itemID)); break }
                if case .failure = event { break }
            }
        }
        return stored
    }

    private static func captureDays(_ selection: ResolvedPhotoSelection) -> Set<CaptureDay> {
        Set(selection.itemsIncludingStackMembers.compactMap { try? CaptureDay(time: $0.time) })
    }
}
