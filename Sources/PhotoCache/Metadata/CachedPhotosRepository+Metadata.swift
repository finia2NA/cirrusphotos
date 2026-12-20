import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    /// Joins the ordinary cached-first timeline pipeline and returns only a value
    /// validated in this repository run. Derived resources use this before
    /// admitting network work based on timeline geometry.
    func verifiedTimelineSnapshot(
        collection: PhotoCollectionDescriptor
    ) async throws -> TimelineSnapshot {
        var failure: RepositoryError?
        for await event in timeline(collection: collection, pendingRemovals: false) {
            try Task.checkCancellation()
            switch event {
            case .value(let snapshot, let verified):
                if verified { return snapshot }
            case .failure(let error):
                failure = error
            }
        }
        throw failure ?? RepositoryError.stale("The requested timeline could not be validated.")
    }

    /// The stored catalog of `key`. Every page job reads its collection's timeline, so the
    /// decoded catalog is reused while the stored bytes are unchanged.
    func storedCatalog(_ key: CollectionKey) async throws -> StoredCollectionCatalog? {
        let known = metadata.storedTimelines[key]
        let stored = try await store.metadataCatalog(key, reusing: known?.stored)
        // A newer read may have replaced the memo while this one waited.
        guard metadata.storedTimelines[key]?.stored.fingerprint == known?.stored.fingerprint else { return stored }
        if let stored {
            let snapshot = stored.fingerprint == known?.stored.fingerprint ? known?.snapshot : nil
            metadata.storedTimelines[key] = StoredTimeline(stored: stored, snapshot: snapshot)
        } else {
            metadata.storedTimelines.removeValue(forKey: key)
        }
        return stored
    }

    /// The stored catalog of `key` and its timeline, built once per stored catalog.
    func storedTimeline(_ key: CollectionKey) async throws -> (stored: StoredCollectionCatalog, snapshot: TimelineSnapshot)? {
        guard let stored = try await storedCatalog(key) else { return nil }
        if let memo = metadata.storedTimelines[key], memo.stored.fingerprint == stored.fingerprint, let snapshot = memo.snapshot {
            return (stored, snapshot)
        }
        let snapshot = try CollectionDayPager.snapshot(catalog: stored.catalog)
        if metadata.storedTimelines[key]?.stored.fingerprint == stored.fingerprint { metadata.storedTimelines[key]?.snapshot = snapshot }
        return (stored, snapshot)
    }

    /// `pendingRemovals` shows the pending removals of local writes in the cached value; internal
    /// readers that need the authoritative geometry pass false.
    public func timeline(collection: PhotoCollectionDescriptor,
                         pendingRemovals: Bool = true) -> AsyncStream<ResourceEvent<TimelineSnapshot>> {
        let subscriber = UUID()
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
            producer.task = Task {
                do { try await initializeMetadataEngine() }
                catch { continuation.yield(.failure(RepositoryError.record(error, operation: "Timeline"))); continuation.finish(); return }
                let validation = runID
                let refreshRevision = metadata.refreshRevision
                let epoch = metadata.admissionEpoch
                let mutationEpoch = metadata.mutationEpochs[collection, default: 0]
                let stored = try? await storedTimeline(CollectionKey(namespace: metadataNamespace(for: collection), collection: collection))
                guard !Task.isCancelled, isAdmitted(epoch), mutationEpoch == metadata.mutationEpochs[collection, default: 0] else { continuation.finish(); return }
                let cached = stored?.stored
                let snapshot = stored?.snapshot
                let mutationInProgress = collectionMutationInProgress(collection)
                if let snapshot {
                    let validated = !mutationInProgress && cached?.validatedRun == validation
                    if metadata.latestTimelines[collection] == nil { metadata.latestTimelines[collection] = snapshot }
                    // A superseded job can leave a newer catalog that no view heard of. An
                    // unvalidated one is adopted by the job below once it is confirmed.
                    else if validated { adoptTimeline(snapshot, collection: collection) }
                    // Pending removals show in the yielded value only; the stored timeline stays authoritative.
                    if pendingRemovals, let cached, let adjusted = pendingTimeline(cached.catalog, collection: collection) {
                        continuation.yield(.value(adjusted, verified: false))
                    } else {
                        continuation.yield(.value(snapshot, verified: validated))
                    }
                }
                let decision = mutationInProgress ? "mutationInProgress" : cached?.validatedRun == validation && snapshot != nil ? "verifiedCache" : "validate"
                SynologyDiagnostics.metadata.debug("Timeline \(MetadataLog.collection(collection), privacy: .public) cached=\(snapshot == nil ? "none" : cached?.validatedRun == validation ? "verified" : "unverified", privacy: .public) decision=\(decision, privacy: .public)")
                if decision != "validate" { continuation.finish(); return }
                var phase = "Initial timeline"
                do {
                    if snapshot == nil, collection.supportsInitialTimeline {
                        let initial = try await initialTimeline(id: subscriber, collection: collection)
                        guard !Task.isCancelled else { continuation.finish(); return }
                        // Views keep the timeline they show until the full one replaces it.
                        if metadata.latestTimelines[collection] == nil { metadata.latestTimelines[collection] = initial }
                        continuation.yield(.value(initial, verified: false))
                    }
                    phase = "Full timeline"
                    let requestedValidation = validationRun(for: collection)
                    let task = registerTimeline(collection: collection, subscriber: subscriber)
                    let current = try await task.value
                    guard !Task.isCancelled else { continuation.finish(); return }
                    continuation.yield(.value(current,
                                              verified: requestedValidation == validationRun(for: collection)))
                } catch {
                    if !Task.isCancelled, refreshRevision != metadata.refreshRevision {
                        // Refresh cancelled the shared read; this reader still needs a current answer.
                        for await event in timeline(collection: collection, pendingRemovals: pendingRemovals) { continuation.yield(event) }
                    } else if !Task.isCancelled && !(error is CancellationError) {
                        continuation.yield(.failure(RepositoryError.record(error, operation: phase)))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.task?.cancel()
                Task { await self.releaseTimeline(collection: collection, subscriber: subscriber) }
            }
        }
    }

    public func page(_ section: TimelineSection, collection: PhotoCollectionDescriptor,
                     useCachedPages: Bool = true, allowNetwork: Bool = true,
                     priority: RequestPriority = .visible,
                     pendingRemovals: Bool = true) -> AsyncStream<ResourceEvent<PhotoPageSnapshot>> {
        if collection.isMapFilter { return mapFilterPage(section, collection: collection, allowNetwork: allowNetwork, priority: priority) }
        if collection.isLibraryFilter {
            return libraryFilterPage(section, collection: collection, allowNetwork: allowNetwork, priority: priority)
        }
        let subscriber = UUID()
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
            producer.task = Task {
                do {
                    try await initializeMetadataEngine()
                    let address = try DayPageAddress(section: section, collection: collection)
                    defer { finishExpectedMetadataDemand(address) }
                    guard let key = CacheKey.page(scope: collection.contentScope, namespace: namespace, section: section, collection: collection) else { throw CollectionCatalogError.invalidAddress }
                    let epoch = metadata.admissionEpoch
                    let mutationEpoch = metadata.mutationEpochs[collection, default: 0]
                    let read = beginPendingRead()
                    defer { endPendingRead(read) }
                    let cached = useCachedPages ? try await store.metadataPage(address, namespace: metadataNamespace(for: collection), currentRun: runID) : nil
                    guard !Task.isCancelled, isAdmitted(epoch), mutationEpoch == metadata.mutationEpochs[collection, default: 0] else { continuation.finish(); return }
                    let mutationInProgress = collectionMutationInProgress(collection)
                    if let cached {
                        let visible: PhotoPageSnapshot
                        if mutationInProgress {
                            visible = PhotoPageSnapshot(address: cached.address, membershipRevision: cached.membershipRevision,
                                membershipVerified: false, slots: cached.slots.map { PhotoItemSlot(itemID: $0.itemID, item: $0.item, verified: false) })
                        } else { visible = cached }
                        let shown = applyingPendingOverlay(visible, collection: collection, since: read, removals: pendingRemovals)
                        continuation.yield(.value(shown, verified: shown.verified))
                    }
                    // A day with a pending removal waits for the write's read-back, which invalidates it.
                    let decision = mutationInProgress ? "mutationInProgress"
                        : pendingRemovals && hasPendingRemovals(collection, day: address.day) ? "pendingRemoval"
                        : cached?.verified == true ? "verifiedCache" : !allowNetwork ? "networkDisabled" : "pageJob"
                    SynologyDiagnostics.metadata.debug("Page \(MetadataLog.page(section, collection: collection), privacy: .public) cached=\(cached.map { $0.verified ? "verified" : "unverified" } ?? "none", privacy: .public) decision=\(decision, privacy: .public) priority=\(String(describing: priority), privacy: .public)")
                    guard decision == "pageJob" else { continuation.finish(); return }
                    let task = registerPage(section, collection: collection, key: key, subscriber: subscriber, priority: priority, forceMembership: !useCachedPages)
                    let current = try await task.value
                    guard !Task.isCancelled else { continuation.finish(); return }
                    let shown = applyingPendingOverlay(current, collection: collection, since: read, removals: pendingRemovals)
                    continuation.yield(.value(shown, verified: shown.verified))
                } catch {
                    if !Task.isCancelled && !(error is CancellationError) && !(error is NetworkGateError && priority == .prefetch) {
                        continuation.yield(.failure(RepositoryError.record(error, operation: "Page",
                            context: "\(MetadataLog.page(section, collection: collection)) priority=\(priority)")))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.task?.cancel()
                Task { await self.releasePage(key: CacheKey.page(scope: collection.contentScope, namespace: self.namespace, section: section, collection: collection), subscriber: subscriber) }
            }
        }
    }

    func collectionMutationInProgress(_ collection: PhotoCollectionDescriptor) -> Bool {
        (metadata.albums.mutationWriting && collection.albumID != nil && collection.albumID == metadata.albums.mutationID) || metadata.people.mutationCollections.contains(collection)
    }

    /// Cached filter facets of a stored (non-session-derived) collection, or nil when the
    /// metadata engine was reset or the collection mutated while reading.
    func cachedFilterPages(collection: PhotoCollectionDescriptor, days: Set<CaptureDay>?) async throws -> [MetadataFilterPage]? {
        try await initializeMetadataEngine()
        let epoch = metadata.admissionEpoch
        let mutationEpoch = metadata.mutationEpochs[collection, default: 0]
        let pages = try await store.metadataFilterPages(metadataNamespace(for: collection), collection: collection, days: days, currentRun: runID)
        guard isAdmitted(epoch), mutationEpoch == metadata.mutationEpochs[collection, default: 0] else { return nil }
        guard collectionMutationInProgress(collection) else { return pages }
        return pages.map { MetadataFilterPage(address: $0.address, entries: $0.entries, verified: false) }
    }

    /// The positions in `sections` whose stored page `page` would yield as verified without a
    /// request. Empty when that cannot be decided, so the caller reads those pages one by one.
    func storedVerifiedPages(_ sections: [TimelineSection], collection: PhotoCollectionDescriptor) async -> Set<Int> {
        guard !collection.isSessionDerived, (try? await initializeMetadataEngine()) != nil else { return [] }
        let epoch = metadata.admissionEpoch
        let mutationEpoch = metadata.mutationEpochs[collection, default: 0]
        let addresses = sections.map { try? DayPageAddress(section: $0, collection: collection) }
        guard let verified = try? await store.metadataVerifiedPages(addresses.compactMap { $0 }, namespace: metadataNamespace(for: collection), currentRun: runID),
              isAdmitted(epoch), mutationEpoch == metadata.mutationEpochs[collection, default: 0],
              !collectionMutationInProgress(collection) else { return [] }
        let positions = addresses.indices.filter { index in
            guard let address = addresses[index], verified.contains(address) else { return false }
            return !hasPendingRemovals(collection, day: address.day)
        }
        SynologyDiagnostics.metadata.debug("Pages verified in the cache without reading them \(MetadataLog.collection(collection), privacy: .public) verified=\(positions.count, privacy: .public) of=\(sections.count, privacy: .public)")
        return Set(positions)
    }

    /// Fetches metadata for a session-translated descriptor without reading or writing
    /// authoritative page-cache keys. Used only to reconstruct a frozen viewer playlist.
    func transientPage(_ section: TimelineSection,
                       collection: PhotoCollectionDescriptor,
                       priority: RequestPriority) async throws -> [PhotoItem] {
        if section.limit == 0 { return [] }
        let read = beginPendingRead()
        defer { endPendingRead(read) }
        let id = UUID()
        let token = try await captureMetadataWorkToken(
            resource: .transient(collection), jobID: id
        )
        try await gate.acquire(.metadata, priority: priority, id: id)
        defer { Task { await gate.release(.metadata) } }
        try await connect()
        guard let newest = section.list.first, let oldest = section.list.last else { throw CollectionCatalogError.invalidAddress }
        let request = try CollectionPageRequest(collection: collection, order: !collection.usesItemCatalog ? .timeline : .takenTimeDescending,
                                                newestDay: CaptureDay(year: newest.year, month: newest.month, day: newest.day),
                                                oldestDay: CaptureDay(year: oldest.year, month: oldest.month, day: oldest.day), offset: section.offset, limit: section.limit)
        let items = try await client.readCollectionBatch(request, fields: .fullPage).items
        guard await metadataTokenIsCurrent(token) else { throw CancellationError() }
        return applyingPendingOverlay(items, collection: collection, since: read)
    }

    /// Emits authoritative metadata replacements caused by local mutations. Normal startup
    /// reads use `timeline(collection:)`; this stream keeps views current without polling.
    public func timelineRefreshes(collection: PhotoCollectionDescriptor) -> AsyncStream<ResourceEvent<TimelineSnapshot>> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            metadata.refreshObservers[collection, default: [:]][id] = continuation
            continuation.onTermination = { @Sendable _ in
                Task { await self.removeTimelineRefreshObserver(collection: collection, id: id) }
            }
        }
    }

    public func promotePage(_ section: TimelineSection,
                            collection: PhotoCollectionDescriptor) async {
        guard let key = CacheKey.page(scope: collection.contentScope, namespace: namespace, section: section, collection: collection) else { return }
        if collection.isLibraryFilter {
            promoteLibraryFilterSources(section, collection: collection)
            return
        }
        if let filterID = collection.mapFilterID, let ids = metadata.sessions.mapFilters[filterID]?.idsBySection[section] {
            for id in ids {
                if let job = metadata.detailJobByID[PhotoItemIdentity(scope: metadataNamespace(for: collection).scope, itemID: id)] { await gate.promote(job) }
            }
            return
        }
        if let address = try? DayPageAddress(section: section, collection: collection) { await promoteMetadataPage(address) }
        if let job = metadata.pageJobs[key] { await gate.promote(job.id) }
    }

    private func initialTimeline(id: UUID, collection: PhotoCollectionDescriptor) async throws -> TimelineSnapshot {
        metadata.initialSubscribers.insert(id)
        defer { metadata.initialSubscribers.remove(id); cancelIdleLogin() }
        let token = try await captureMetadataWorkToken(resource: .transient(collection), jobID: id, collection: collection)
        try await connect()
        try await reconcileMetadataSource(for: collection)
        let catalog = try await acquireCollectionCatalog(collection, initial: true).catalog
        guard await metadataTokenIsCurrent(token) else { throw CancellationError() }
        return try CollectionDayPager.snapshot(catalog: catalog)
    }

    /// The current version of an unshared owned album from the album list validated this run.
    /// Shared albums can gain items from recipients, which no probe has covered, so they get none.
    private func unsharedAlbumVersion(_ collection: PhotoCollectionDescriptor) async -> Int64? {
        guard let albumID = collection.albumID,
              let cached = try? await store.metadataAlbumSummaries(personalMetadataNamespace),
              cached.validatedRun == albumListValidationRun(),
              let album = cached.albums.first(where: { $0.id == albumID && !$0.isIncoming }), !album.shared else { return nil }
        return album.version
    }

    /// Makes a validated timeline the one selections verify against, and tells the open views,
    /// whose selections would otherwise be refused until they reload.
    private func adoptTimeline(_ snapshot: TimelineSnapshot, collection: PhotoCollectionDescriptor) {
        guard metadata.latestTimelines[collection]?.sections != snapshot.sections else { return }
        metadata.latestTimelines[collection] = snapshot
        publishTimelineProjection(snapshot, collection: collection)
    }

    private func registerTimeline(collection: PhotoCollectionDescriptor,
                                  subscriber: UUID) -> Task<TimelineSnapshot, Error> {
        if var job = metadata.timelineJobs[collection] {
            job.subscribers.insert(subscriber)
            metadata.timelineJobs[collection] = job
            return job.task
        }
        let id = UUID()
        let mutationEpoch = metadata.mutationEpochs[collection, default: 0]
        let task = Task<TimelineSnapshot, Error> {
            let token = try await captureMetadataWorkToken(resource: .timeline(collection), jobID: id, collection: collection)
            try await connect()
            try await reconcileMetadataSource(for: collection)
            let admission = try await store.metadataAdmission(metadataNamespace(for: collection))
            let key = CollectionKey(namespace: metadataNamespace(for: collection), collection: collection)
            // Reconciliation can prove the stored catalog for this run (untouched folders).
            let stored = try await storedTimeline(key)
            if let stored, stored.stored.validatedRun == runID {
                guard mutationEpoch == metadata.mutationEpochs[collection, default: 0],
                      await metadataTokenIsCurrent(token) else { throw CancellationError() }
                SynologyDiagnostics.metadata.debug("Timeline validated by reconciliation without a read \(MetadataLog.collection(collection), privacy: .public)")
                adoptTimeline(stored.snapshot, collection: collection)
                return stored.snapshot
            }
            // Refresh restarts the album list along with the open albums; the version it reads can
            // save this album's scan.
            if stored?.stored.sourceVersion != nil, let list = metadata.albums.listJob { _ = try? await list.task.value }
            // Observed before the read, so a recorded version never claims a newer catalog.
            let albumVersion = await unsharedAlbumVersion(collection)
            if let albumVersion {
                guard mutationEpoch == metadata.mutationEpochs[collection, default: 0],
                      await metadataTokenIsCurrent(token) else { throw CancellationError() }
                if let stored = try await store.validateMetadataCatalogByVersion(albumVersion, key: key, currentRun: runID, admission: admission) {
                    SynologyDiagnostics.metadata.debug("Timeline validated by album version without a read \(MetadataLog.collection(collection), privacy: .public)")
                    let snapshot = try CollectionDayPager.snapshot(catalog: stored)
                    adoptTimeline(snapshot, collection: collection)
                    return snapshot
                }
            }
            let acquired = try await acquireCollectionCatalog(collection)
            let catalog = acquired.catalog
            try Task.checkCancellation()
            guard mutationEpoch == metadata.mutationEpochs[collection, default: 0],
                  await metadataTokenIsCurrent(token) else { throw CancellationError() }
            try await store.storeMetadataCatalog(catalog, key: CollectionKey(namespace: metadataNamespace(for: collection), collection: collection),
                                                 validatedRun: runID, admission: admission)
            if let membership = acquired.membership {
                for (section, ids) in zip(membership.grouped.snapshot.sections, membership.grouped.itemIDsBySection) {
                    let address = try DayPageAddress(section: section, collection: collection)
                    guard let generation = try await store.metadataDayGeneration(CollectionKey(namespace: metadataNamespace(for: collection), collection: collection), day: address.day) else { throw CollectionCatalogError.invalidCoverage }
                    let read = try DayPageRead(address: address, dayCount: section.list[0].itemCount, membershipGeneration: UInt64(generation))
                    let replaced = try await store.storeMetadataIdentityPage(read, entries: ids.map { DayTimelineEntry(id: $0, time: membership.times[$0]!) },
                                                                            namespace: metadataNamespace(for: collection), currentRun: runID, admission: admission)
                    if replaced { publishMetadataInvalidation(collection: collection, days: [address.day]) }
                }
                if let albumVersion {
                    try await store.storeMetadataCatalogSourceVersion(albumVersion, key: key, validatedRun: runID, admission: admission)
                }
            }
            guard await metadataTokenIsCurrent(token) else { throw MetadataAdmissionError.superseded }
            let snapshot = try CollectionDayPager.snapshot(catalog: catalog)
            adoptTimeline(snapshot, collection: collection)
            return snapshot
        }
        metadata.timelineJobs[collection] = SharedJob(id: id, task: task, subscribers: [subscriber])
        return task
    }

    private func registerPage(_ section: TimelineSection, collection: PhotoCollectionDescriptor,
                              key: String, subscriber: UUID, priority: RequestPriority, forceMembership: Bool) -> Task<PhotoPageSnapshot, Error> {
        let mutationEpoch = metadata.mutationEpochs[collection, default: 0]
        if var job = metadata.pageJobs[key], metadata.pageJobEpochs[key] == mutationEpoch,
           (metadata.pageJobSourceRevisions[key] == nil
            || metadata.pageJobSourceRevisions[key] == collection.contentScope.space.map { metadata[source: $0].revision }),
           !forceMembership || metadata.forcedMembershipJobs.contains(key) {
            job.subscribers.insert(subscriber); metadata.pageJobs[key] = job
            if priority == .visible, let address = try? DayPageAddress(section: section, collection: collection) {
                Task { await promoteMetadataPage(address) }
            }
            return job.task
        }
        metadata.pageJobs.removeValue(forKey: key)?.task.cancel()
        SynologyDiagnostics.metadata.debug("Page job started \(MetadataLog.page(section, collection: collection), privacy: .public) priority=\(String(describing: priority), privacy: .public) forceMembership=\(forceMembership, privacy: .public)")
        let id = UUID()
        let task = Task<PhotoPageSnapshot, Error> {
            let token = try await captureMetadataWorkToken(resource: .page(key: key, collection: collection), jobID: id, collection: collection)
            try await connect()
            try await reconcileMetadataSource(for: collection)
            // The caller's section can predate the verified timeline; read the day as it is now.
            var descriptor = try await currentDescriptor(section, in: verifiedTimelineSnapshot(collection: collection), collection: collection)
            guard await metadataTokenIsCurrent(token) else { throw MetadataAdmissionError.superseded }
            if let space = collection.contentScope.space { metadata.pageJobSourceRevisions[key] = metadata[source: space].revision }
            var result: PhotoPageSnapshot?
            for attempt in 0..<2 {
                do {
                    result = try await materializeCurrentPage(descriptor, collection: collection, priority: priority, forceMembership: forceMembership)
                    break
                } catch {
                    guard attempt == 0, await metadataTokenIsCurrent(token), !Task.isCancelled else {
                        try await reportPersistentDisagreement(error, descriptor: descriptor, collection: collection, token: token)
                        throw error
                    }
                    let snapshot: TimelineSnapshot
                    if let mismatch = error as? MetadataMembershipReadFailure {
                        SynologyDiagnostics.metadata.info("Page retry after membership recovery \(MetadataLog.page(descriptor, collection: collection), privacy: .public) cause=\(error.logSummary, privacy: .public)")
                        snapshot = try await recoverCollectionMembership(collection, failedReadRevision: mismatch.revision)
                    } else if error is MetadataAdmissionError {
                        SynologyDiagnostics.metadata.info("Page retry with the verified timeline \(MetadataLog.page(descriptor, collection: collection), privacy: .public) cause=\(error.logSummary, privacy: .public)")
                        snapshot = try await verifiedTimelineSnapshot(collection: collection)
                    } else { throw error }
                    descriptor = try currentDescriptor(descriptor, in: snapshot, collection: collection)
                }
            }
            guard let page = result else { throw CollectionCatalogError.invalidCoverage }
            guard await metadataTokenIsCurrent(token) else { throw MetadataAdmissionError.superseded }
            publishCollectionPage(key: key)
            return page
        }
        metadata.pageJobs[key] = SharedJob(id: id, task: task, subscribers: [subscriber])
        metadata.pageJobEpochs[key] = mutationEpoch
        metadata.pageJobSourceRevisions.removeValue(forKey: key)
        if forceMembership { metadata.forcedMembershipJobs.insert(key) } else { metadata.forcedMembershipJobs.remove(key) }
        return task
    }

    /// The section of `snapshot` with the day page `section` addresses. A day the verified
    /// timeline no longer lists makes the request superseded rather than malformed.
    private func currentDescriptor(_ section: TimelineSection, in snapshot: TimelineSnapshot,
                                   collection: PhotoCollectionDescriptor) throws -> TimelineSection {
        let address = try DayPageAddress(section: section, collection: collection)
        // Compares fields: building an address per section validates a calendar date each time.
        let day = address.day
        guard let current = snapshot.sections.first(where: {
            $0.offset == address.offset && $0.list.count == 1
                && $0.list[0].day == day.day && $0.list[0].month == day.month && $0.list[0].year == day.year
        }) else {
            SynologyDiagnostics.metadata.info("Page superseded, the verified timeline no longer lists its day \(MetadataLog.page(address, count: section.list.first?.itemCount), privacy: .public)")
            throw MetadataAdmissionError.superseded
        }
        if current.list != section.list {
            SynologyDiagnostics.metadata.info("Page geometry superseded \(MetadataLog.page(address, count: section.list.first?.itemCount), privacy: .public) currentCount=\(current.list.first?.itemCount ?? 0, privacy: .public)")
        }
        return current
    }

    /// A retried read superseded again while the work is current and the verified timeline still
    /// lists the day exactly as read: the timeline and the stored catalog disagree, a local
    /// inconsistency that is reported instead of ending as stale work.
    private func reportPersistentDisagreement(_ error: any Error, descriptor: TimelineSection,
                                              collection: PhotoCollectionDescriptor, token: MetadataWorkToken) async throws {
        guard case MetadataAdmissionError.superseded = error, !Task.isCancelled,
              await metadataTokenIsCurrent(token),
              let snapshot = try? await verifiedTimelineSnapshot(collection: collection),
              (try? currentDescriptor(descriptor, in: snapshot, collection: collection)) == descriptor else { return }
        SynologyDiagnostics.metadata.error("Verified timeline and stored catalog disagree \(MetadataLog.page(descriptor, collection: collection), privacy: .public)")
        throw CollectionCatalogError.invalidCoverage
    }

    private func materializeCurrentPage(_ section: TimelineSection, collection: PhotoCollectionDescriptor,
                                        priority: RequestPriority, forceMembership: Bool) async throws -> PhotoPageSnapshot {
        // The membership check reads no items: an unverified page is read again from the NAS anyway.
        if !forceMembership, let address = try? DayPageAddress(section: section, collection: collection),
           try await store.metadataPageMembershipVerified(address, namespace: metadataNamespace(for: collection), currentRun: runID),
           let known = try await store.metadataPage(address, namespace: metadataNamespace(for: collection), currentRun: runID), known.membershipVerified {
            let missing = known.slots.filter { !$0.verified }.map(\.itemID)
            if missing.isEmpty {
                SynologyDiagnostics.metadata.debug("Page verified from stored membership and details \(MetadataLog.page(address), privacy: .public)")
                return known
            }
            if missing.count == known.slots.count || missing.count > MetadataReadPlanner.lookupBatchSize {
                return try await loadMetadataPage(section, collection: collection, priority: priority)
            }
            SynologyDiagnostics.metadata.debug("Page membership stored, details missing \(MetadataLog.page(address), privacy: .public) missing=\(missing.count, privacy: .public)")
            let revision = try await store.metadataState(metadataNamespace(for: collection)).revision
            _ = try await resolveMetadataItems(missing, priority: priority, collection: collection)
            guard let page = try await store.metadataPage(address, namespace: metadataNamespace(for: collection), currentRun: runID) else { throw CacheError.storage }
            guard page.membershipVerified else { throw MetadataMembershipReadFailure(revision: revision, cause: CollectionCatalogError.invalidCoverage) }
            return page
        }
        return try await loadMetadataPage(section, collection: collection, priority: priority)
    }

    private func releaseTimeline(collection: PhotoCollectionDescriptor, subscriber: UUID) {
        metadata.initialSubscribers.remove(subscriber)
        guard var job = metadata.timelineJobs[collection] else { cancelIdleLogin(); return }
        job.subscribers.remove(subscriber)
        if job.subscribers.isEmpty { job.task.cancel(); metadata.timelineJobs.removeValue(forKey: collection); cancelIdleLogin() }
        else { metadata.timelineJobs[collection] = job }
    }

    private func releasePage(key: String?, subscriber: UUID) {
        guard let key, var job = metadata.pageJobs[key] else { return }
        job.subscribers.remove(subscriber)
        if job.subscribers.isEmpty {
            job.task.cancel(); metadata.pageJobs.removeValue(forKey: key); metadata.pageJobEpochs.removeValue(forKey: key); metadata.pageJobSourceRevisions.removeValue(forKey: key); metadata.forcedMembershipJobs.remove(key)
            cancelIdleLogin()
        }
        else { metadata.pageJobs[key] = job }
    }

    func validationRun(for collection: PhotoCollectionDescriptor) -> String {
        "\(runID):\(metadata.admissionEpoch):\(collection.rawValue):\(metadata.mutationEpochs[collection, default: 0])"
    }

    public func latestTimelineSnapshot(collection: PhotoCollectionDescriptor) -> TimelineSnapshot? {
        metadata.latestTimelines[collection]
    }

    private func removeTimelineRefreshObserver(collection: PhotoCollectionDescriptor, id: UUID) {
        metadata.refreshObservers[collection]?.removeValue(forKey: id)
    }
}
