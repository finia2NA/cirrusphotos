import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    func favoriteState(for space: PhotoSpace) -> RepositoryFavoriteState { favoriteStates[space]! }

    /// Single-item convenience wrapper over setFavoritesBatch so viewer behavior
    /// does not fork into a separate pipeline.
    public func setFavorite(itemID: Int64, item: PhotoItem? = nil,
                            in section: TimelineSection,
                            collection: PhotoCollectionDescriptor,
                            to favorite: Bool,
                            progress: (@Sendable (_ confirmedIDs: [Int64]) -> Void)? = nil) async throws {
        var itemsByID: [Int64: PhotoItem] = [:]
        if let item {
            itemsByID[itemID] = item
        } else if let cached = await cachedItem(itemID: itemID, section: section, collection: collection) {
            itemsByID[itemID] = cached
        }
        let action = SelectionFavoriteAction(
            affectedIDs: [itemID],
            targetFavorite: favorite,
            sectionsByID: [itemID: section],
            collection: collection,
            itemsByID: itemsByID
        )
        try await setFavoritesBatch(action: action, progress: progress)
    }

    /// Executes an already-prepared batch favorite mutation with chunking, optimistic publication,
    /// rollback on failure, and an authoritative Favorites refresh. `progress` receives the IDs of
    /// each confirmed chunk. A failure after the first chunk throws `BatchFavoriteError` naming
    /// the failed and unsubmitted IDs; earlier failures affect every ID.
    public func setFavoritesBatch(action: SelectionFavoriteAction,
                                  progress: (@Sendable (_ confirmedIDs: [Int64]) -> Void)? = nil) async throws {
        let source = mediaCollection(for: action.collection)
        guard source.incomingAlbumIdentity == nil, !source.isSessionDerived else {
            throw RepositoryError.unavailable("Favorites are unavailable for shared album photos.")
        }
        let space = try await itemActionSpace(itemIDs: action.affectedIDs, collection: source)
        let favorites = favoriteState(for: space)
        let favoriteCollection = PhotoCollectionDescriptor.favorites(space)
        let scopedNamespace = MetadataNamespace(account: namespace, scope: .space(space))
        let allIDs = action.affectedIDs
        guard !allIDs.isEmpty else { return }
        let target = action.targetFavorite

        // 1. Atomically reject or claim every affected ID against pendingIDs
        for id in allIDs {
            guard !favorites.pendingIDs.contains(id) else {
                throw RepositoryError.busy("A favorite change is already in progress.")
            }
        }
        for id in allIDs {
            favorites.pendingIDs.insert(id)
        }

        let previous = favorites.writeTail
        let operation = Task<Void, Error> {
            defer {
                for id in allIDs {
                    favorites.pendingIDs.remove(id)
                }
            }
            await previous?.value
            let metadataToken = try await self.captureMetadataWorkToken(
                resource: .mutation, jobID: UUID()
            )
            if let expectedFingerprint = action.expectedTimelineFingerprint {
                guard let currentSnapshot = self.metadata.latestTimelines[action.collection],
                      currentSnapshot.fingerprint == expectedFingerprint else {
                    throw RepositoryError.stale("The collection changed before the favorite update. Try again.")
                }
            }
            // Nothing throws from here until this write schedules its own refresh, so the earlier
            // write's refresh is replaced and never lost.
            favorites.refreshTask?.cancel()
            // Advance the Favorites mutation epoch once before the action
            self.metadata.mutationEpochs[favoriteCollection, default: 0] &+= 1
            let days = Self.favoriteDays(ids: allIDs, items: action.itemsByID)
            favorites.addRefreshDays(days)

            if self.metadata.initialized, let admission = try? await self.store.metadataAdmission(scopedNamespace) {
                try? await self.store.invalidateMetadataCollection(CollectionKey(namespace: scopedNamespace, collection: favoriteCollection),
                                                                    days: days, admission: admission)
            }

            // Every scope that shows these items: the space, and the album the selection came from.
            var scopes: [PhotoContentScope] = [.space(space)]
            if source.albumID != nil { scopes.append(source.contentScope) }
            func identities(_ ids: some Sequence<Int64>) -> Set<PhotoItemIdentity> {
                Set(ids.flatMap { id in scopes.map { PhotoItemIdentity(scope: $0, itemID: id) } })
            }
            func changes(_ values: [Int64: Bool], scopes: [PhotoContentScope]) -> [PhotoItemChange] {
                scopes.map { PhotoItemChange(items: [:], favoriteValues: values, scope: $0) }
            }

            // Record previous values for all affected IDs
            var previousValues: [Int64: Bool] = [:]
            for id in allIDs {
                let prev = self.pendingFavorite(PhotoItemIdentity(scope: .space(space), itemID: id))
                    ?? action.itemsByID[id]?.isFavorite ?? !target
                previousValues[id] = prev
            }

            // Show the target value at once, in every scope, until the write settles it.
            var expected: [PhotoItemIdentity: PendingItemFields] = [:]
            for identity in identities(allIDs) { expected[identity] = PendingItemFields(favorite: target) }
            self.setPending(expected)

            // Connect once, then call transport sequentially in fixed-size chunks
            let chunkSize = 100
            let chunks = stride(from: 0, to: allIDs.count, by: chunkSize).map {
                Array(allIDs[$0..<min($0 + chunkSize, allIDs.count)])
            }

            var successfulIDs: [Int64] = []
            var failedOrUnsubmittedIDs: [Int64] = []
            var writeError: (any Error)? = nil

            do {
                try await self.connect()
                for (chunkIndex, chunk) in chunks.enumerated() {
                    do {
                        try await self.client.setFavorite(itemIDs: chunk, favorite: target, space: space)
                        successfulIDs.append(contentsOf: chunk)
                        progress?(chunk)
                        let values = Dictionary(uniqueKeysWithValues: chunk.map { ($0, target) })
                        var stored: [PhotoContentScope] = []
                        if await self.metadataTokenIsCurrent(metadataToken), self.metadata.initialized,
                           let admission = try? await self.store.metadataAdmission(scopedNamespace) {
                            if (try? await self.store.applyMetadataFavoriteValues(values, namespace: scopedNamespace,
                                                                                  admission: admission)) != nil {
                                stored.append(.space(space))
                            }
                            try? await self.store.invalidateMetadataAlbumCopies(scopedNamespace, ids: chunk, keeping: source.albumID,
                                                                               admission: admission)
                            if source.albumID != nil {
                                let albumNamespace = self.metadataNamespace(for: source)
                                if let albumAdmission = try? await self.store.metadataAdmission(albumNamespace),
                                   (try? await self.store.applyMetadataFavoriteValues(values, namespace: albumNamespace,
                                                                                      admission: albumAdmission)) != nil {
                                    stored.append(source.contentScope)
                                }
                            }
                        }
                        // A scope whose patch could not be stored keeps the expected value until the refresh.
                        for scope in scopes where !stored.contains(scope) {
                            for id in chunk { favorites.unstoredValues[PhotoItemIdentity(scope: scope, itemID: id)] = target }
                        }
                        let settled = Set(chunk.flatMap { id in stored.map { PhotoItemIdentity(scope: $0, itemID: id) } })
                        for identity in settled { favorites.unstoredValues.removeValue(forKey: identity) }
                        self.settlePending(settled, field: .favorite, authoritative: changes(values, scopes: stored))
                        if target {
                            // Photos added back return to an open Favorites view before its refresh.
                            await self.settlePendingRemovals(ids: Set(chunk), collections: [favoriteCollection])
                        } else {
                            // Unfavorited items leave an open Favorites view until its refresh.
                            await self.setPendingRemovals(await self.pendingRemovalCandidates(chunk, namespaces: [scopedNamespace],
                                                                                              where: { $0 == favoriteCollection }))
                        }
                    } catch {
                        writeError = error
                        let failedStart = chunkIndex * chunkSize
                        failedOrUnsubmittedIDs = Array(allIDs[failedStart...])
                        break
                    }
                }
            } catch {
                writeError = error
                failedOrUnsubmittedIDs = allIDs
            }

            if !failedOrUnsubmittedIDs.isEmpty {
                // Advance mutation epoch to reject older in-flight Favorites metadata
                self.metadata.mutationEpochs[favoriteCollection, default: 0] &+= 1

                // Roll back failed and unsubmitted IDs only
                var rollbackMap: [Int64: Bool] = [:]
                for id in failedOrUnsubmittedIDs {
                    rollbackMap[id] = previousValues[id] ?? !target
                }
                self.settlePending(identities(failedOrUnsubmittedIDs), field: .favorite,
                                   authoritative: changes(rollbackMap, scopes: scopes))
                await self.settlePendingRemovals(ids: Set(failedOrUnsubmittedIDs), collections: [favoriteCollection])

                // Even a write that was never sent withdrew the Favorites validation and outdated
                // the selections of open Favorites views, so they always get a new timeline.
                self.scheduleFavoritesRefresh(space: space)

                let outcome = BatchFavoriteOutcome(
                    successfulCount: successfulIDs.count,
                    failedIDs: failedOrUnsubmittedIDs
                )
                throw BatchFavoriteError(
                    outcome: outcome,
                    underlyingError: writeError ?? RepositoryError.unexpected("Write failed")
                )
            }

            self.scheduleFavoritesRefresh(space: space)
        }

        favorites.writeTail = Task { _ = try? await operation.value }
        try await operation.value
    }

    /// The Favorites days a write can change: the capture days of its items, or `nil` (every
    /// day) when any item or capture time is unknown.
    static func favoriteDays(ids: [Int64], items: [Int64: PhotoItem]) -> Set<CaptureDay>? {
        var days: Set<CaptureDay> = []
        for id in ids {
            guard let time = items[id]?.time, let day = try? CaptureDay(time: time) else { return nil }
            days.insert(day)
        }
        return days
    }

    private func cachedItem(itemID: Int64, section: TimelineSection,
                            collection: PhotoCollectionDescriptor) async -> PhotoItem? {
        guard metadata.initialized,
              let details = try? await store.metadataDetails(metadataNamespace(for: collection), ids: [itemID], currentRun: runID) else { return nil }
        return details[itemID]?.item
    }

    func scheduleFavoritesRefresh(space: PhotoSpace) {
        let favorites = favoriteState(for: space)
        let collection = PhotoCollectionDescriptor.favorites(space)
        favorites.refreshTask?.cancel()
        let epoch = metadata.mutationEpochs[collection, default: 0]
        favorites.refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
            await self?.refreshFavoritesAfterMutation(epoch: epoch, space: space)
        }
    }

    private func refreshFavoritesAfterMutation(epoch: UInt64, space: PhotoSpace) async {
        let collection = PhotoCollectionDescriptor.favorites(space)
        let favorites = favoriteState(for: space)
        let scopedNamespace = metadataNamespace(for: collection)
        metadata.timelineJobs.removeValue(forKey: collection)?.task.cancel()
        let id = UUID()
        do {
            let token = try await captureMetadataWorkToken(
                resource: .transient(collection), jobID: id, collection: collection
            )
            try await initializeMetadataEngine()
            try await connect()
            try await reconcileMetadataSource(for: collection)
            let admission = try await store.metadataAdmission(scopedNamespace)
            let catalog = try await acquireCollectionCatalog(collection).catalog
            guard epoch == metadata.mutationEpochs[collection, default: 0], await metadataTokenIsCurrent(token) else { return }
            let days = favorites.refreshDays ?? Set(catalog.days.map(\.day))
            try await store.storeMetadataCatalog(catalog, key: CollectionKey(namespace: scopedNamespace, collection: collection),
                                                 validatedRun: runID, admission: admission, invalidateDays: days)
            // A write that started meanwhile advanced the epoch and keeps its days for its own refresh.
            guard epoch == metadata.mutationEpochs[collection, default: 0], await metadataTokenIsCurrent(token) else { return }
            favorites.refreshDays = []
            settleUnstoredFavorites(favorites)
            await settlePendingRemovals(collections: [collection], publishTimelines: false)
            let snapshot = try CollectionDayPager.snapshot(catalog: catalog)
            metadata.latestTimelines[collection] = snapshot
            publishTimelineProjection(snapshot, collection: collection)
            publishMetadataInvalidation(collection: collection)
            favorites.refreshTask = nil
        } catch {
            guard epoch == metadata.mutationEpochs[collection, default: 0],
                  !(error is CancellationError) else { return }
            await settlePendingRemovals(collections: [collection])
            for observer in metadata.refreshObservers[collection]?.values ?? [:].values {
                observer.yield(.failure(RepositoryError.record(error, operation: "Favorites refresh")))
            }
            favorites.refreshTask = nil
        }
    }

    /// Confirmed values that could not be patched into the cache settle once a refresh succeeded.
    private func settleUnstoredFavorites(_ favorites: RepositoryFavoriteState) {
        guard !favorites.unstoredValues.isEmpty else { return }
        let values = favorites.unstoredValues
        favorites.unstoredValues = [:]
        let changes = Dictionary(grouping: values, by: \.key.scope).map { scope, entries in
            PhotoItemChange(items: [:], favoriteValues: Dictionary(uniqueKeysWithValues: entries.map { ($0.key.itemID, $0.value) }), scope: scope)
        }
        settlePending(Set(values.keys), field: .favorite, authoritative: changes)
    }

    func publishTimelineProjection(_ snapshot: TimelineSnapshot,
                                           collection: PhotoCollectionDescriptor,
                                           verified: Bool = true) {
        for observer in metadata.refreshObservers[collection]?.values ?? [:].values {
            observer.yield(.value(snapshot, verified: verified))
        }
    }
}
