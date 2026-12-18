import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

actor BatchedMetadataTransport: TestPhotosTransport {
    let catalog: CollectionDayCatalog
    let rows: [PhotoItem]
    let delay: Duration
    var requests: [CollectionPageRequest] = []
    var active = 0
    var maximumActive = 0
    var catalogs = 0
    var badResponsesRemaining: Int
    var transportFailuresRemaining = 0
    var detailCalls = 0
    func failNextTransport() { transportFailuresRemaining = 1 }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { detailCalls += 1; return rows.filter { ids.contains($0.id) } }
    func detailCallCount() -> Int { detailCalls }
    init(delay: Duration = .milliseconds(10), days: Int = 69, badResponses: Int = 0) throws {
        badResponsesRemaining = badResponses
        self.delay = delay
        let newest = try CaptureDay(year: 2024, month: 6, day: 30)
        let counts = try (0..<days).map { offset in
            try CollectionDayCount(day: CaptureDay(time: newest.startTime - Int64(offset) * 86400), count: days == 69 && offset == 68 ? 4 : 5)
        }
        catalog = try CollectionDayCatalog(days: counts, completeness: .complete)
        var rows: [PhotoItem] = []
        for entry in counts {
            for within in 0..<entry.count {
                let id = rows.count + 1
                rows.append(try JSONDecoder().decode(PhotoItem.self, from: Data("{\"id\":\(id),\"time\":\(entry.day.startTime + Int64(entry.count - within)),\"type\":\"photo\"}".utf8)))
            }
        }
        self.rows = rows
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog { catalogs += 1; return catalog }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        requests.append(request)
        if transportFailuresRemaining > 0 { transportFailuresRemaining -= 1; throw SynologyAPIError.transport("fixture failure") }
        let bad = badResponsesRemaining > 0
        if bad { badResponsesRemaining -= 1 }
        active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        try await Task.sleep(for: delay)
        let selected = rows.filter { $0.time >= request.oldestDay.startTime && $0.time <= request.newestDay.endTime }
        let items = Array(selected.dropFirst(request.offset).prefix(request.limit))
        return .init(items: bad ? Array(items.dropLast()) : items, profile: fields)
    }
    func catalogCalls() -> Int { catalogs }
    func stats() -> (requests: [CollectionPageRequest], maximum: Int) { (requests, maximumActive) }
}
final class MetadataBatchAcquisitionTests: XCTestCase, @unchecked Sendable {
    func testWarmerBatches69TinyDaysIntoThreeRequestsWithTwoNetworkSlots() async throws {
        let root = temporaryTestRoot("metadata-69-days"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try BatchedMetadataTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "batch", password: "unused"), cacheRoot: root, transport: transport)
        let snapshot = try await repository.verifiedTimelineSnapshot(collection: .favorites(.personal))
        let loader = TimelineSectionCacheLoader(repository: repository, collection: .favorites(.personal), snapshot: snapshot)
        await loader.loadAll()
        let finished = await waitUntil { await loader.progress().state == .finished }
        XCTAssertTrue(finished)
        let progress = await loader.progress()
        XCTAssertEqual(progress.verified, 69)
        XCTAssertEqual(progress.failed, 0)
        let stats = await transport.stats()
        XCTAssertEqual(stats.requests.count, 3)
        XCTAssertEqual(stats.requests.map(\.limit).sorted(), [24, 160, 160])
        XCTAssertLessThanOrEqual(stats.maximum, 2)
        XCTAssertTrue(stats.requests.allSatisfy { $0.limit <= 1000 })
    }
    func testCancelingWarmerStopsQueuedBatchesAfterTwoAdmittedRequests() async throws {
        let root = temporaryTestRoot("metadata-batch-cancel"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try BatchedMetadataTransport(delay: .seconds(3))
        let repository = try CachedPhotosRepository(credentials: .init(username: "batch", password: "unused"), cacheRoot: root, transport: transport)
        let snapshot = try await repository.verifiedTimelineSnapshot(collection: .favorites(.personal))
        let loader = TimelineSectionCacheLoader(repository: repository, collection: .favorites(.personal), snapshot: snapshot)
        await loader.loadAll()
        let admitted = await waitUntil { await transport.stats().requests.count == 2 }
        XCTAssertTrue(admitted)
        await loader.cancel()
        try await Task.sleep(for: .milliseconds(30))
        let stats = await transport.stats()
        XCTAssertEqual(stats.requests.count, 2)
        XCTAssertLessThanOrEqual(stats.maximum, 2)
    }
    func testFailed32PageBatchSharesOneCatalogRepairAndOneRetry() async throws {
        let root = temporaryTestRoot("metadata-batch-repair"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try BatchedMetadataTransport(days: 32, badResponses: 1)
        let repository = try CachedPhotosRepository(credentials: .init(username: "batch", password: "unused"), cacheRoot: root, transport: transport)
        let snapshot = try await repository.verifiedTimelineSnapshot(collection: .favorites(.personal))
        let loader = TimelineSectionCacheLoader(repository: repository, collection: .favorites(.personal), snapshot: snapshot)
        await loader.loadAll()
        let finished = await waitUntil { await loader.progress().state == .finished }
        XCTAssertTrue(finished)
        let progress = await loader.progress()
        XCTAssertEqual(progress.verified, 32)
        XCTAssertEqual(progress.failed, 0)
        let stats = await transport.stats()
        let catalogs = await transport.catalogCalls()
        XCTAssertEqual(stats.requests.count, 2)
        XCTAssertEqual(catalogs, 2)
    }

    private func read(_ section: TimelineSection, from repository: CachedPhotosRepository) -> Task<Bool, Never> {
        Task {
            var verified = false
            for await event in await repository.page(section, collection: .favorites(.personal), priority: .prefetch) {
                if case .value(_, true) = event { verified = true }
            }
            return verified
        }
    }

    /// The background sync and a filter scan read the same days. The second announces its batch
    /// while the first has queued only some pages, then joins the jobs already running.
    func testSecondReaderAnnouncingQueuedPagesDoesNotHoldBackTheBatch() async throws {
        let root = temporaryTestRoot("metadata-two-readers"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try BatchedMetadataTransport(days: 2)
        let repository = try CachedPhotosRepository(credentials: .init(username: "batch", password: "unused"), cacheRoot: root, transport: transport)
        let collection = PhotoCollectionDescriptor.favorites(.personal)
        let sections = try await repository.verifiedTimelineSnapshot(collection: collection).sections
        let address = try DayPageAddress(section: sections[0], collection: collection)
        let first = await repository.beginMetadataPageDemandBatch(sections, collection: collection)
        var readers = [read(sections[0], from: repository)]
        let queued = await waitUntil { await repository.metadata.pendingPages[address] != nil }
        XCTAssertTrue(queued)

        let second = await repository.beginMetadataPageDemandBatch(sections, collection: collection)
        readers += [read(sections[0], from: repository), read(sections[1], from: repository), read(sections[1], from: repository)]
        let finished = await waitUntil { await repository.metadata.pageJobs.isEmpty }
        XCTAssertTrue(finished, "The queued pages are read while both batches are still open")
        // Releases the readers if the assertion above failed.
        await repository.endMetadataPageDemandBatch(second)
        await repository.endMetadataPageDemandBatch(first)
        for reader in readers {
            let verified = await reader.value
            XCTAssertTrue(verified)
        }
        let stats = await transport.stats()
        XCTAssertEqual(stats.requests.count, 1, "Both readers share one request")
    }

    /// How day one becomes visible: not at all, promoted before or after its read is queued, or
    /// by a visible reader joining the prefetch job.
    private enum Raise { case none, early, join, promoteQueued }
    /// Whether day one is read while day two, announced with it, has not been asked for.
    private func dayOneLoads(_ raise: Raise) async throws -> Bool {
        let root = temporaryTestRoot("metadata-raise"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try BatchedMetadataTransport(days: 2)
        let repository = try CachedPhotosRepository(credentials: .init(username: "batch", password: "unused"), cacheRoot: root, transport: transport)
        let collection = PhotoCollectionDescriptor.favorites(.personal)
        let sections = try await repository.verifiedTimelineSnapshot(collection: collection).sections
        let address = try DayPageAddress(section: sections[0], collection: collection)
        let batch = await repository.beginMetadataPageDemandBatch(sections, collection: collection)
        if raise == .early { await repository.promotePage(sections[0], collection: collection) }
        var readers = [read(sections[0], from: repository)]
        if raise != .early {
            let queued = await waitUntil { await repository.metadata.pendingPages[address] != nil }
            XCTAssertTrue(queued)
        }
        if raise == .join {
            readers.append(Task {
                var verified = false
                for await event in await repository.page(sections[0], collection: collection, priority: .visible) {
                    if case .value(_, true) = event { verified = true }
                }
                return verified
            })
        }
        if raise == .promoteQueued { await repository.promotePage(sections[0], collection: collection) }
        let loaded = await waitUntil(timeout: .seconds(2)) { await transport.stats().requests.count == 1 }
        await repository.endMetadataPageDemandBatch(batch)
        for reader in readers {
            let verified = await reader.value
            XCTAssertTrue(verified)
        }
        let requests = await transport.stats().requests.count
        XCTAssertEqual(requests, 1, "Every reader shares one request")
        return loaded
    }
    func testPrefetchedPageWaitsForItsBatch() async throws {
        let loaded = try await dayOneLoads(.none)
        XCTAssertFalse(loaded)
    }
    func testPromotingAQueuedPageDoesNotWaitForItsBatch() async throws {
        let loaded = try await dayOneLoads(.promoteQueued)
        XCTAssertTrue(loaded)
    }
    func testPromotionBeforeThePageIsQueuedIsKept() async throws {
        let loaded = try await dayOneLoads(.early)
        XCTAssertTrue(loaded)
    }
    func testVisibleReaderJoiningAPrefetchRaisesIt() async throws {
        let loaded = try await dayOneLoads(.join)
        XCTAssertTrue(loaded)
    }

    func testResetWhileAFlushIsScheduledKeepsLaterPagesLoading() async throws {
        let root = temporaryTestRoot("metadata-reset-flush"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try BatchedMetadataTransport(days: 2)
        let repository = try CachedPhotosRepository(credentials: .init(username: "batch", password: "unused"), cacheRoot: root, transport: transport)
        let collection = PhotoCollectionDescriptor.favorites(.personal)
        let sections = try await repository.verifiedTimelineSnapshot(collection: collection).sections
        let address = try DayPageAddress(section: sections[0], collection: collection)
        let batch = await repository.beginMetadataPageDemandBatch(sections, collection: collection)
        let canceled = read(sections[0], from: repository)
        let queued = await waitUntil { await repository.metadata.pendingPages[address] != nil }
        XCTAssertTrue(queued)
        let scheduled = await repository.scheduleFlushThenCancelMetadataWork(batch)
        XCTAssertTrue(scheduled)
        _ = await canceled.value

        let later = read(sections[1], from: repository)
        let finished = await waitUntil { await transport.stats().requests.count == 1 }
        XCTAssertTrue(finished)
        if !finished { later.cancel() }
        let verified = await later.value
        XCTAssertTrue(verified)
    }
}

private extension CachedPhotosRepository {
    /// Runs without suspending, so the cancellation always lands before the flush.
    /// Returns whether a flush was scheduled.
    func scheduleFlushThenCancelMetadataWork(_ batch: UUID) -> Bool {
        endMetadataPageDemandBatch(batch)
        defer { cancelNormalizedMetadataWork() }
        return metadata.flushJob != nil
    }
}
