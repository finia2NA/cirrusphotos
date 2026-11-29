import Foundation
import GRDB
import XCTest
import SynologyAPI
@testable import PhotoCache

/// A Personal library whose days the test edits; the Diff feed reports each removed ID once.
private actor GeometryTransport: TestPhotosTransport {
    private var days: [CaptureDay: [Int64]]
    private var deleted: [Int64] = []
    private var version: Int64 = 1
    private(set) var batchRequests: [CollectionPageRequest] = []
    private(set) var catalogReads = 0

    init(days: [CaptureDay: [Int64]]) { self.days = days }

    /// Removes `id` from the library as a deletion elsewhere would.
    func remove(_ id: Int64) {
        for (day, ids) in days { days[day] = ids.filter { $0 != id } }
        days = days.filter { !$0.value.isEmpty }
        deleted.append(id)
        version += 1
    }

    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { .init(diffVersion: version, versionTime: version) }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        defer { deleted.removeAll() }
        return .init(cursor: .init(diffVersion: version, versionTime: version), modifiedItemIDs: [], deletedItemIDs: deleted)
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        catalogReads += 1
        return try CollectionDayCatalog(days: days.map { try CollectionDayCount(day: $0.key, count: $0.value.count) },
                                        completeness: initial ? .partial : .complete)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        batchRequests.append(request)
        let ids = days.keys.filter { $0 <= request.newestDay && $0 >= request.oldestDay }.sorted(by: >).flatMap { days[$0]! }
        let window = ids.dropFirst(request.offset).prefix(request.limit)
        return try CollectionBatchResult(items: window.map { try photo($0) }, profile: fields)
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { try ids.map(photo) }

    private func photo(_ id: Int64) throws -> PhotoItem {
        let day = days.first { $0.value.contains(id) }!.key
        return try JSONDecoder().decode(PhotoItem.self, from: Data("{\"id\":\(id),\"time\":\(day.startTime + id),\"type\":\"photo\"}".utf8))
    }
}

/// A page request names the geometry its caller last saw. When the collection's verified
/// timeline has changed meanwhile, the request is superseded work, not a coverage failure.
final class StalePageGeometryTests: XCTestCase, @unchecked Sendable {
    private let newer = try! CaptureDay(year: 2024, month: 1, day: 2)
    private let older = try! CaptureDay(year: 2024, month: 1, day: 1)

    private func events(_ stream: AsyncStream<ResourceEvent<PhotoPageSnapshot>>) async -> [ResourceEvent<PhotoPageSnapshot>] {
        var events: [ResourceEvent<PhotoPageSnapshot>] = []
        for await event in stream { events.append(event) }
        return events
    }

    private func failures(_ events: [ResourceEvent<PhotoPageSnapshot>]) -> [RepositoryError] {
        events.compactMap { if case .failure(let error) = $0 { error } else { nil } }
    }

    private func repository(_ transport: GeometryTransport, _ name: String) throws -> (CachedPhotosRepository, URL) {
        let root = temporaryTestRoot(name)
        return (try CachedPhotosRepository(credentials: .init(username: "geometry", password: "unused"), cacheRoot: root, transport: transport), root)
    }

    /// The caller still holds a day count of two after the NAS dropped one of its items.
    func testPageWithStaleDayCountIsServedFromCurrentGeometry() async throws {
        let transport = GeometryTransport(days: [newer: [1, 2], older: [3]])
        let (repository, root) = try repository(transport, "stale-count")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try await repository.verifiedTimelineSnapshot(collection: .library(.personal))
        let staleSection = try XCTUnwrap(old.sections.first { $0.list.first?.day == 2 })
        XCTAssertEqual(staleSection.list.first?.itemCount, 2)

        await transport.remove(2)
        try await repository.reconcileMetadataSource(force: true)
        let current = try await repository.verifiedTimelineSnapshot(collection: .library(.personal))
        XCTAssertEqual(current.sections.first { $0.list.first?.day == 2 }?.list.first?.itemCount, 1)

        let received = await events(repository.page(staleSection, collection: .library(.personal)))
        XCTAssertEqual(failures(received), [], "a stale day count is superseded work, not a coverage failure")
        guard case .value(let page, let verified)? = received.last else { return XCTFail("no page") }
        XCTAssertTrue(verified)
        XCTAssertEqual(page.slots.map(\.itemID), [1])
        let requests = await transport.batchRequests
        XCTAssertEqual(requests.map(\.limit), [1], "the page is read once, with the current count")
    }

    /// The page job was admitted with the current count, but the catalog changed before its
    /// queued read was planned: the job retries once with the new geometry.
    func testCatalogChangeBeforePlanningRetriesWithCurrentGeometry() async throws {
        let transport = GeometryTransport(days: [newer: [1, 2], older: [3]])
        let (repository, root) = try repository(transport, "stale-planning")
        defer { try? FileManager.default.removeItem(at: root) }
        let collection = PhotoCollectionDescriptor.library(.personal)
        let old = try await repository.verifiedTimelineSnapshot(collection: collection)
        let staleSection = try XCTUnwrap(old.sections.first { $0.list.first?.day == 2 })
        let address = try DayPageAddress(section: staleSection, collection: collection)
        // The older day stays expected, so the queued read waits for the batch to end.
        let batch = await repository.beginMetadataPageDemandBatch(old.sections, collection: collection)
        let reader = Task { await self.events(repository.page(staleSection, collection: collection, priority: .prefetch)) }
        let queued = await waitUntil { await repository.metadata.pendingPages[address] != nil }
        XCTAssertTrue(queued)

        await transport.remove(2)
        try await repository.reconcileMetadataSource(force: true)
        _ = try await repository.verifiedTimelineSnapshot(collection: collection)
        await repository.endMetadataPageDemandBatch(batch)

        let received = await reader.value
        XCTAssertEqual(failures(received), [])
        guard case .value(let page, let verified)? = received.last else { return XCTFail("no page") }
        XCTAssertTrue(verified)
        XCTAssertEqual(page.slots.map(\.itemID), [1])
        let requests = await transport.batchRequests
        XCTAssertEqual(requests.map(\.limit), [1], "the stale demand never reaches the NAS")
    }

    /// The verified timeline lists the day but its stored day record is gone and stays gone: a
    /// local inconsistency, reported as a coverage failure rather than ending as stale work.
    func testPersistentTimelineAndDayRecordDisagreementIsReported() async throws {
        let transport = GeometryTransport(days: [newer: [1, 2], older: [3]])
        let (repository, root) = try repository(transport, "inconsistent-day")
        defer { try? FileManager.default.removeItem(at: root) }
        let collection = PhotoCollectionDescriptor.library(.personal)
        let snapshot = try await repository.verifiedTimelineSnapshot(collection: collection)
        let section = try XCTUnwrap(snapshot.sections.first { $0.list.first?.day == 2 })
        let key = CollectionKey(namespace: await repository.personalMetadataNamespace, collection: collection)
        let newerID = newer.id
        _ = try await repository.store.database.write { db in
            try CollectionDayRecord.filter { $0.namespace == key.namespace.key && $0.collection == key.collection.rawValue && $0.day == newerID }
                .deleteAll(db)
        }

        let received = await events(repository.page(section, collection: collection))
        let errors = failures(received)
        XCTAssertEqual(errors.map(\.kindName), ["unexpected"], "\(errors)")
        XCTAssertEqual(errors.first?.localizedDescription, CollectionCatalogError.invalidCoverage.localizedDescription)
        let requests = await transport.batchRequests
        XCTAssertEqual(requests, [])
    }

    /// The caller still shows a day whose only item the NAS removed.
    func testPageForVanishedDayEndsStale() async throws {
        let transport = GeometryTransport(days: [newer: [1], older: [3]])
        let (repository, root) = try repository(transport, "stale-day")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try await repository.verifiedTimelineSnapshot(collection: .library(.personal))
        let staleSection = try XCTUnwrap(old.sections.first { $0.list.first?.day == 2 })

        await transport.remove(1)
        try await repository.reconcileMetadataSource(force: true)
        let current = try await repository.verifiedTimelineSnapshot(collection: .library(.personal))
        XCTAssertNil(current.sections.first { $0.list.first?.day == 2 })

        let received = await events(repository.page(staleSection, collection: .library(.personal)))
        let errors = failures(received)
        XCTAssertEqual(errors.map(\.kindName), ["stale"], "a vanished day is superseded work, not an unexpected failure")
        let requests = await transport.batchRequests
        XCTAssertEqual(requests, [], "no NAS page read for a day the current timeline no longer has")
    }
}
