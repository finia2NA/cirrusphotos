import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    @discardableResult public func registerLibraryFilter(_ registration: LibraryFilterRegistration) throws -> PhotoSelectionAuthority {
        try storeLibraryFilter(registration)
        return selectionAuthority(collection: registration.descriptor, snapshot: registration.snapshot)!
    }

    @discardableResult public func replaceLibraryFilterSnapshot(_ registration: LibraryFilterRegistration) throws -> PhotoSelectionAuthority {
        try storeLibraryFilter(registration)
        return selectionAuthority(collection: registration.descriptor, snapshot: registration.snapshot)!
    }

    private func storeLibraryFilter(_ registration: LibraryFilterRegistration) throws {
        guard let id = registration.descriptor.libraryFilterID,
              registration.referencesBySection.count == registration.snapshot.sections.count,
              registration.descriptor.contentScope == registration.sourceCollection.contentScope else {
            throw RepositoryError.unexpected("An invalid library filter registration was supplied.")
        }
        guard !metadata.resetInProgress else { throw MetadataAdmissionError.resetInProgress }
        if isMutating(.album), let id = registration.sourceCollection.albumID, id == metadata.albums.mutationID {
            throw RepositoryError.stale("The album is changing. Try the filter again after it refreshes.")
        }
        if registration.sourceCollection.isMapFilter && metadata.latestTimelines[registration.sourceCollection] == nil {
            throw RepositoryError.stale("The source collection is no longer available.")
        }
        var mapping: [TimelineSection: [LibraryFilterReference]] = [:]
        for (section, references) in zip(registration.snapshot.sections, registration.referencesBySection) {
            mapping[section] = references
        }
        metadata.sessions.deferredUnregisters.remove(registration.descriptor)
        installSelectionRetention(registration.descriptor)
        metadata.sessions.libraryFilters[id] = .init(registrationID: UUID(), metadataEpoch: metadata.admissionEpoch,
                                            registration: registration, referencesBySection: mapping)
        metadata.latestTimelines[registration.descriptor] = registration.snapshot
    }

    public func unregisterLibraryFilter(_ descriptor: PhotoCollectionDescriptor) {
        if deferSelectionUnregister(descriptor) { return }
        removeLibraryFilter(descriptor)
    }

    func removeLibraryFilter(_ descriptor: PhotoCollectionDescriptor) {
        guard let id = descriptor.libraryFilterID,
              metadata.sessions.libraryFilters.removeValue(forKey: id) != nil else { return }
        metadata.sessions.selectionRetentions.removeValue(forKey: descriptor)
        metadata.latestTimelines.removeValue(forKey: descriptor)
    }

    func libraryFilterPage(_ section: TimelineSection, collection: PhotoCollectionDescriptor,
                           allowNetwork: Bool, priority: RequestPriority) -> AsyncStream<ResourceEvent<PhotoPageSnapshot>> {
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
            producer.task = Task {
                let subscriber = UUID()
                metadata.directSubscribers.insert(subscriber)
                defer { metadata.directSubscribers.remove(subscriber); cancelIdleLogin() }
                do {
                    try await initializeMetadataEngine()
                    guard let id = collection.libraryFilterID, let state = metadata.sessions.libraryFilters[id],
                          let references = state.referencesBySection[section] else { throw RepositoryError.stale("This library filter is no longer available.") }
                    let sourceScope = mediaCollection(for: state.registration.sourceCollection)
                    guard !sourceScope.isLibraryFilter else { throw RepositoryError.stale("The source collection is no longer available.") }
                    let address = try DayPageAddress(section: section, collection: collection)
                    let ids = references.map(\.itemID)
                    func current() -> Bool {
                        // The filter re-registers as its scan grows; this page stays valid while its own membership is unchanged.
                        guard !Task.isCancelled, metadata.admissionEpoch == state.metadataEpoch,
                              let live = metadata.sessions.libraryFilters[id],
                              live.registrationID == state.registrationID || live.referencesBySection[section] == references
                        else { return false }
                        let source = metadata.latestTimelines[state.registration.sourceCollection]
                        return !(state.registration.sourceCollection.isMapFilter && source == nil)
                    }
                    let matcher = LibraryFilterMatcher(state.registration.filter)
                    func snapshot(_ details: [Int64: PhotoItemSlot]) -> PhotoPageSnapshot {
                        let slots = references.map { reference -> PhotoItemSlot in
                            let id = reference.itemID
                            guard let detail = details[id], let item = detail.item,
                                  matcher.matches(LibraryFilterValues(item)),
                                  let time = state.registration.sourceCollection.membershipTime(for: item),
                                  (try? CaptureDay(time: time)) == address.day else {
                                return PhotoItemSlot(itemID: id, item: nil, verified: false)
                            }
                            return PhotoItemSlot(itemID: id, item: item, verified: detail.verified && reference.sourceVerified)
                        }
                        return PhotoPageSnapshot(address: address, membershipRevision: state.registration.revision, membershipVerified: references.allSatisfy(\.sourceVerified), slots: slots)
                    }
                    let read = beginPendingRead()
                    defer { endPendingRead(read) }
                    let cached = snapshot(try await store.metadataDetails(metadataNamespace(for: state.registration.sourceCollection), ids: ids, currentRun: runID))
                    guard current() else { continuation.finish(); return }
                    if cached.slots.contains(where: { $0.item != nil }) {
                        continuation.yield(.value(applyingPendingOverlay(cached, collection: sourceScope, since: read), verified: cached.verified))
                    }
                    guard allowNetwork && !cached.verified && references.allSatisfy(\.sourceVerified) else { continuation.finish(); return }
                    try await connect()
                    try await reconcileMetadataSource(for: state.registration.sourceCollection)
                    guard current() else { continuation.finish(); return }
                    _ = try await resolveMetadataItems(ids, priority: priority, collection: state.registration.sourceCollection)
                    guard current() else { continuation.finish(); return }
                    let result = snapshot(try await store.metadataDetails(metadataNamespace(for: state.registration.sourceCollection), ids: ids, currentRun: runID))
                    guard current() else { continuation.finish(); return }
                    guard result.verified else { throw RepositoryError.stale("The requested photos no longer match this filter.") }
                    continuation.yield(.value(applyingPendingOverlay(result, collection: sourceScope, since: read), verified: true))
                } catch {
                    if !Task.isCancelled { continuation.yield(.failure(RepositoryError.record(error, operation: "Filter page"))) }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in producer.task?.cancel() }
        }
    }

    /// The cached hidden files of shown stacks in a stacked view, for display totals only; they
    /// are not verified. An entry is nil where the member's detail isn't cached.
    public func cachedStackMembers(of itemIDs: [Int64], in collection: PhotoCollectionDescriptor) async -> [Int64: [PhotoItem?]] {
        guard let id = collection.libraryFilterID, let state = metadata.sessions.libraryFilters[id] else { return [:] }
        let membersByID = itemIDs.reduce(into: [Int64: [Int64]]()) { result, shownID in
            if let members = state.registration.stackMembers[shownID] { result[shownID] = members.map(\.itemID) }
        }
        guard !membersByID.isEmpty else { return [:] }
        let details = (try? await store.metadataDetails(metadataNamespace(for: state.registration.sourceCollection),
                                                        ids: membersByID.values.flatMap { $0 }, currentRun: runID)) ?? [:]
        return membersByID.mapValues { $0.map { details[$0]?.item } }
    }

    func promoteLibraryFilterSources(_ section: TimelineSection, collection: PhotoCollectionDescriptor) {
        guard let id = collection.libraryFilterID, let state = metadata.sessions.libraryFilters[id],
              let references = state.referencesBySection[section] else { return }
        let scope = metadataNamespace(for: state.registration.sourceCollection).scope
        for reference in references {
            if let job = metadata.detailJobByID[PhotoItemIdentity(scope: scope, itemID: reference.itemID)] { Task { await gate.promote(job) } }
        }
    }
}
