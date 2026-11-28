import Foundation
import SynologyAPI
import TimelineCore

/// One geotagged library item retained for the map surface.
public struct PhotoLocationRecord: Codable, Sendable, Equatable {
    public let id: Int64
    public let time: Int64
    public let coordinate: PhotoCoordinate
    public let thumbnail: ThumbnailInfo?

    public init(id: Int64, time: Int64, coordinate: PhotoCoordinate, thumbnail: ThumbnailInfo?) {
        self.id = id
        self.time = time
        self.coordinate = coordinate
        self.thumbnail = thumbnail
    }
}

/// Opaque dependency identity for a published location record set. Consumers may
/// only return it when registering a derived Map collection.
public struct LocationIndexRevision: Sendable, Equatable, Hashable {
    let rawValue: UInt64
    let space: PhotoSpace

    init(_ rawValue: UInt64, space: PhotoSpace) { self.rawValue = rawValue; self.space = space }
}

public struct LocationIndexValue: Sendable, Equatable {
    public let records: [PhotoLocationRecord]
    public let revision: LocationIndexRevision
}

/// Progress and results of the shared whole-library location scan.
public enum LocationIndexEvent: Sendable {
    case cached(LocationIndexValue)
    case progress(scanned: Int, total: Int?)
    case completed(LocationIndexValue, verified: Bool)
    case failure(String)
}

extension CachedPhotosRepository {
    static let locationScanPageLimit = 1000
    static let locationScanPageCap = 2048

    /// Projection changes of one space. Personal replays its stored projection on
    /// subscribe; Shared publishes only when its records or verification change.
    public func locationIndexChanges(space: PhotoSpace) -> AsyncStream<LocationIndexEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            switch space {
            case .personal:
                metadata.locations.projectionObservers[id] = continuation
                Task { await self.publishStoredLocationProjection() }
            case .shared:
                metadata.sharedLocations.observers[id] = continuation
            }
            continuation.onTermination = { @Sendable _ in Task { await self.removeLocationChangeObserver(id, space: space) } }
        }
    }
    private func removeLocationChangeObserver(_ id: UUID, space: PhotoSpace) {
        switch space {
        case .personal: metadata.locations.projectionObservers.removeValue(forKey: id)
        case .shared: metadata.sharedLocations.observers.removeValue(forKey: id)
        }
    }

    func publishStoredLocationProjection() async {
        guard metadata.initialized, !metadata.resetInProgress,
              !metadata.sessions.mapFilters.isEmpty || !metadata.locations.projectionObservers.isEmpty else {
            metadata.locations.projectionLoaded = false
            return
        }
        let epoch = metadata.admissionEpoch
        let revision = metadata.locations.revision
        guard let projection = try? await store.metadataLocationProjection(personalMetadataNamespace),
              isAdmitted(epoch) else { return }
        guard revision == metadata.locations.revision else {
            metadata.locations.projectionLoaded = false
            scheduleLocationProjectionPublication()
            return
        }
        let state = projection.state, records = projection.records
        let verified = state.inventoryComplete && (metadata.inventoryCurrent || metadataSourceCurrent(.personal))
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        metadata.locations.projectionLoaded = true
        guard metadata.locations.records != byID || metadata.locations.lastPublishedInventoryVerified != verified else { return }
        metadata.locations.lastPublishedInventoryVerified = verified
        let value = acceptLocationRecords(records, space: .personal)
        for observer in metadata.locations.projectionObservers.values { observer.yield(.completed(value, verified: verified)) }
    }

    /// Full rows are already available from the bounded read that changed them.
    /// Keep dependency updates O(changed IDs), and coalesce Map presentation arrays.
    func publishLocationItemChanges(_ items: [PhotoItem], deletedIDs: [Int64] = [], coverageChanged: Bool = false) {
        guard !metadata.sessions.mapFilters.isEmpty || !metadata.locations.projectionObservers.isEmpty else {
            metadata.locations.projectionLoaded = false
            return
        }
        guard metadata.locations.projectionLoaded else { scheduleLocationProjectionPublication(); return }
        var changed = false
        for id in deletedIDs { if metadata.locations.records.removeValue(forKey: id) != nil { changed = true } }
        for item in items {
            let record = PhotoLocationRecord(item)
            if metadata.locations.records[item.id] != record {
                metadata.locations.records[item.id] = record
                changed = true
            }
        }
        if changed {
            metadata.locations.revision &+= 1
            invalidateMapFiltersForLocationChange(space: .personal)
        }
        if changed || coverageChanged { scheduleLocationProjectionPublication() }
    }
    private func scheduleLocationProjectionPublication() {
        guard metadata.locations.publicationTask == nil else { return }
        let id = UUID()
        metadata.locations.publicationID = id
        metadata.locations.publicationTask = Task {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, metadata.locations.publicationID == id else { return }
            metadata.locations.publicationTask = nil
            metadata.locations.publicationID = nil
            if !metadata.locations.projectionLoaded { await publishStoredLocationProjection(); return }
            let epoch = metadata.admissionEpoch
            guard !metadata.locations.projectionObservers.isEmpty,
                  let state = try? await store.metadataState(personalMetadataNamespace),
                  isAdmitted(epoch) else { return }
            let records = metadata.locations.records.values.sorted(by: PhotoLocationRecord.newestFirst)
            let verified = state.inventoryComplete && (metadata.inventoryCurrent || metadataSourceCurrent(.personal))
            metadata.locations.lastPublishedInventoryVerified = verified
            let value = LocationIndexValue(records: records, revision: LocationIndexRevision(metadata.locations.revision, space: .personal))
            for observer in metadata.locations.projectionObservers.values { observer.yield(.completed(value, verified: verified)) }
        }
    }

    /// Map is a projection of the space's all-item inventory. It owns no source cursor:
    /// a complete stored inventory is current once this run proved it (scan or Diff);
    /// otherwise one coalesced scan rebuilds it.
    public func locationIndex(space: PhotoSpace) -> AsyncStream<LocationIndexEvent> {
        let subscriber = UUID()
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            producer.task = Task {
                beginLocationIndexSubscription(subscriber, space: space, continuation: continuation)
                do {
                    try await initializeMetadataEngine()
                    let epoch = metadata.admissionEpoch
                    let namespace = metadataNamespace(for: space)
                    let cached = try await store.metadataLocationProjection(namespace)
                    guard isAdmitted(epoch), !Task.isCancelled else { throw CancellationError() }
                    // Personal clears its proof where the inventory is trimmed; Shared clears it here.
                    if space == .shared { metadata.sharedLocations.current = metadata.sharedLocations.current && cached.state.inventoryComplete }
                    if !cached.records.isEmpty { continuation.yield(.cached(acceptLocationRecords(cached.records, space: space))) }
                    try await connect()
                    try await reconcileMetadataSource(space: space)
                    let projection = try await store.metadataLocationProjection(namespace, currentOnly: true)
                    guard isAdmitted(epoch), !Task.isCancelled else { throw CancellationError() }
                    var records = projection.records
                    if !projection.state.inventoryComplete || !(locationInventoryProven(space) || metadataSourceCurrent(space)) {
                        let cause = "inventoryComplete=\(projection.state.inventoryComplete) inventoryCurrent=\(locationInventoryProven(space)) "
                            + "sourceCurrent=\(metadataSourceCurrent(space)) sourceUnavailable=\(metadata[source: space].sourceUnavailable)"
                        SynologyDiagnostics.diff.notice("\(space.rawValue, privacy: .public) Map scan: \(cause, privacy: .public)")
                        if space == .personal { _ = try await verifiedTimelineSnapshot(collection: .library(.personal)) }
                        records = try await registerLocationScan(space, subscriber: subscriber).value
                        guard isAdmitted(epoch), !Task.isCancelled else { throw CancellationError() }
                    }
                    continuation.yield(.completed(acceptLocationRecords(records, space: space), verified: true))
                } catch {
                    let operation = space == .shared ? "Shared location index" : "Location index"
                    if !Task.isCancelled { continuation.yield(.failure(RepositoryError.record(error, operation: operation).localizedDescription)) }
                }
                endLocationIndexSubscription(subscriber, space: space)
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.task?.cancel()
                Task { await self.releaseLocationIndexSubscriber(subscriber, space: space) }
            }
        }
    }

    /// This run's proof that the stored inventory is complete: Personal's engine-wide
    /// inventory flag, or a Shared scan that completed this run.
    private func locationInventoryProven(_ space: PhotoSpace) -> Bool {
        space == .shared ? metadata.sharedLocations.current : metadata.inventoryCurrent
    }

    /// Personal index streams receive scan progress; a Shared subscriber keeps the
    /// engine's demand instead, and its scan reports progress on the change stream.
    private func beginLocationIndexSubscription(_ subscriber: UUID, space: PhotoSpace,
                                                continuation: AsyncStream<LocationIndexEvent>.Continuation) {
        switch space {
        case .personal: metadata.locations.indexObservers[subscriber] = continuation
        case .shared: metadata.directSubscribers.insert(subscriber)
        }
    }
    private func endLocationIndexSubscription(_ subscriber: UUID, space: PhotoSpace) {
        switch space {
        case .personal: removeLocationIndexSubscriber(subscriber)
        case .shared: metadata.directSubscribers.remove(subscriber); cancelIdleLogin()
        }
    }
    /// A Personal scan outlives its subscribers; the last Shared subscriber cancels its scan.
    private func releaseLocationIndexSubscriber(_ subscriber: UUID, space: PhotoSpace) {
        switch space {
        case .personal: removeLocationIndexSubscriber(subscriber)
        case .shared: releaseSharedLocationScan(subscriber)
        }
    }
    private func registerLocationScan(_ space: PhotoSpace, subscriber: UUID) -> Task<[PhotoLocationRecord], Error> {
        switch space {
        case .personal: registerLocationIndexScan(subscriber: subscriber)
        case .shared: registerSharedLocationScan(subscriber: subscriber)
        }
    }

    /// A scan without a usable Diff cursor has no feed to fence it; an unchanged second
    /// catalog read stands in for the terminal fence, so a change during it fails the scan.
    func requireUnchangedLocationCatalog(_ space: PhotoSpace, scanned catalog: CollectionDayCatalog) async throws {
        let fence = try await acquireCollectionCatalog(.library(space), priority: .prefetch).catalog
        guard fence.completeness == .complete, fence.days == catalog.days else { throw CollectionCatalogError.invalidCoverage }
    }

    private func registerLocationIndexScan(subscriber: UUID) -> Task<[PhotoLocationRecord], Error> {
        if var job = metadata.locations.work {
            job.subscribers.insert(subscriber); metadata.locations.work = job; return job.task
        }
        let id = UUID()
        let task = Task<[PhotoLocationRecord], Error> {
            defer { finishLocationIndexScan(id: id) }
            let token = try await captureMetadataWorkToken(resource: .locationIndex, jobID: id)
            return try await buildMetadataInventory(token: token, id: id)

        }
        metadata.locations.work = SharedJob(id: id, task: task, subscribers: [subscriber])
        return task
    }

    func publishLocationIndexProgress(scanned: Int, total: Int?) {
        let event = LocationIndexEvent.progress(scanned: scanned, total: total)
        for observer in metadata.locations.indexObservers.values { observer.yield(event) }
    }

    private func finishLocationIndexScan(id: UUID) {
        guard metadata.locations.work?.id == id else { return }
        metadata.locations.work = nil
        cancelIdleLogin()
    }

    private func removeLocationIndexSubscriber(_ id: UUID) {
        metadata.locations.indexObservers.removeValue(forKey: id)
        metadata.locations.work?.subscribers.remove(id)
    }

    func acceptLocationRecords(_ records: [PhotoLocationRecord], space: PhotoSpace) -> LocationIndexValue {
        if space == .personal { metadata.locations.projectionLoaded = true }
        let previous = locationRecords(space)
        let next = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let semanticChanged = previous.count != next.count || next.contains { id, record in
            guard let old = previous[id] else { return true }
            return old.time != record.time || old.coordinate != record.coordinate
        }
        if space == .shared {
            metadata.sharedLocations.records = next
            if semanticChanged { metadata.sharedLocations.revision &+= 1 }
        } else {
            metadata.locations.records = next
            if semanticChanged { metadata.locations.revision &+= 1 }
        }
        if semanticChanged { invalidateMapFiltersForLocationChange(space: space) }
        return LocationIndexValue(records: records, revision: LocationIndexRevision(locationRevision(space), space: space))
    }

    func locationRecords(_ space: PhotoSpace) -> [Int64: PhotoLocationRecord] {
        space == .shared ? metadata.sharedLocations.records : metadata.locations.records
    }
    func locationRevision(_ space: PhotoSpace) -> UInt64 {
        space == .shared ? metadata.sharedLocations.revision : metadata.locations.revision
    }
}

extension PhotoLocationRecord {
    init?(_ item: PhotoItem) {
        guard let coordinate = item.coordinate else { return nil }
        self.init(id: item.id, time: item.time, coordinate: coordinate, thumbnail: item.additional?.thumbnail)
    }
    /// Newest first, ties by ID: the order the store returns cached records in.
    static func newestFirst(_ lhs: PhotoLocationRecord, _ rhs: PhotoLocationRecord) -> Bool {
        lhs.time > rhs.time || (lhs.time == rhs.time && lhs.id < rhs.id)
    }
}
