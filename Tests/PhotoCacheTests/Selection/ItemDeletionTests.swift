import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

private actor DeletionTransport: TestPhotosTransport {
    private var existing: [Int64]
    private let refuses: Bool
    private let failsWrite: Bool
    private let times: [Int64: Int64]
    private let located: Bool
    private(set) var deletions: [(ids: [Int64], space: PhotoSpace)] = []
    private(set) var lookups = 0
    /// Holds the read-back after the write while blocked.
    let readBack = TestReleaseGate<Bool>(released: [true])

    /// `times` places items on other days than 2024-01-01.
    init(ids: [Int64], times: [Int64: Int64] = [:], located: Bool = false, refuses: Bool = false, failsWrite: Bool = false) {
        existing = ids
        self.times = times
        self.located = located
        self.refuses = refuses
        self.failsWrite = failsWrite
    }

    private func time(_ id: Int64) -> Int64 { times[id] ?? 1704067200 }

    /// Newest first, then by ID.
    private var ordered: [Int64] {
        existing.sorted { time($0) != time($1) ? time($0) > time($1) : $0 < $1 }
    }

    private func photo(_ id: Int64) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(id).jpg","time":\(time(id)),"type":"photo","additional":{\(located ? #""gps":{"latitude":10,"longitude":20},"# : "")"thumbnail":{"unit_id":\(id + 100),"cache_key":"k\(id)","sm":"ready","m":"ready","xl":"ready"}}}
        """.utf8))
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        guard !existing.isEmpty else { return try CollectionDayCatalog(sections: [], completeness: .complete) }
        var counts: [CaptureDay: Int] = [:]
        for id in existing { counts[try CaptureDay(time: time(id)), default: 0] += 1 }
        let days = counts.keys.sorted(by: >).map { TimelineDay(year: $0.year, month: $0.month, day: $0.day, itemCount: counts[$0]!) }
        return try CollectionDayCatalog(sections: [TimelineSection(offset: 0, limit: existing.count, list: days)], completeness: .complete)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        let inRange = try ordered.filter { id in
            let day = try CaptureDay(time: time(id))
            return day >= request.oldestDay && day <= request.newestDay
        }
        return CollectionBatchResult(items: try inRange.dropFirst(request.offset).prefix(request.limit).map(photo), profile: fields)
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        if !deletions.isEmpty {
            lookups += 1
            try await readBack.wait(for: true)
        }
        return try ids.filter(existing.contains).map(photo)
    }
    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] {
        Array(ordered.map { DayTimelineEntry(id: $0, time: time($0)) }.dropFirst(offset).prefix(limit))
    }
    func albumItems(ids: [Int64], albumID: Int64) async throws -> [PhotoItem] {
        try ids.filter(existing.contains).map(photo)
    }
    func deleteItems(_ itemIDs: [Int64], space: PhotoSpace) async throws {
        deletions.append((itemIDs, space))
        if failsWrite { throw SynologyAPIError.unsupported("Write failed") }
        // The NAS reports the task as done even when it deleted nothing.
        if !refuses { existing.removeAll { itemIDs.contains($0) } }
    }
}

final class ItemDeletionTests: XCTestCase {
    private func selection(_ repository: CachedPhotosRepository, ordinals: [Int]) async throws -> ResolvedPhotoSelection {
        let collection = PhotoCollectionDescriptor.library(.shared)
        let timeline = try await repository.verifiedTimelineSnapshot(collection: collection)
        let authority = await repository.selectionAuthority(collection: collection, snapshot: timeline)
        let snapshot = PhotoSelectionSnapshot(collection: collection, timeline: timeline,
            timelineFingerprint: LibraryIndex(snapshot: timeline).fingerprint,
            selectedOrdinals: IndexSet(ordinals), knownItemIDsByOrdinal: [:], authority: authority)
        let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(snapshot)
        return try XCTUnwrap(resolved)
    }

    private func count(_ repository: CachedPhotosRepository) async throws -> Int {
        let timeline = try await repository.verifiedTimelineSnapshot(collection: .library(.shared))
        return LibraryIndex(snapshot: timeline).totalCount
    }

    func testDeletionConfirmsAbsenceAndRefreshesTimelineAndAnnouncesInvalidation() async throws {
        let root = temporaryTestRoot("item-deletion")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2, 3])
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        let initialCount = try await count(repository)
        XCTAssertEqual(initialCount, 3)
        let resolved = try await selection(repository, ordinals: [0, 1])
        let deleted = try await repository.deleteItems(resolved)
        XCTAssertEqual(deleted, 2)
        let calls = await transport.deletions
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.space, .shared)
        XCTAssertEqual(Set(calls.first?.ids ?? []), Set(resolved.items.map(\.id)))
        let remaining = try await count(repository)
        XCTAssertEqual(remaining, 1)
        var revisions = await repository.metadataCacheResets().makeAsyncIterator()
        let revision = await revisions.next()
        XCTAssertEqual(revision, 0, "Deletion invalidates in place without a reset")
    }

    private func shownIDs(_ repository: CachedPhotosRepository) async throws -> (ids: [Int64], verified: Bool)? {
        let section = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 1)])
        var shown: (ids: [Int64], verified: Bool)?
        for await event in await repository.page(section, collection: .library(.shared), allowNetwork: false) {
            if case .value(let page, let verified) = event { shown = (page.slots.map(\.itemID), verified) }
        }
        return shown
    }

    func testDeletedItemsDisappearBeforeTheReadBack() async throws {
        let root = temporaryTestRoot("item-deletion-pending")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2, 3])
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let resolved = try await selection(repository, ordinals: [0])
        var refreshes = await repository.timelineRefreshes(collection: .library(.shared)).makeAsyncIterator()
        await transport.readBack.block(true)
        let deletion = Task { try await repository.deleteItems(resolved) }
        guard case .value(let provisional, let verified) = await refreshes.next() else { return XCTFail("No provisional timeline") }
        XCTAssertFalse(verified)
        XCTAssertEqual(LibraryIndex(snapshot: provisional).totalCount, 2)
        let readingBack = await waitUntil { await transport.lookups > 0 }
        XCTAssertTrue(readingBack)
        let during = try await shownIDs(repository)
        XCTAssertEqual(during?.ids, [2, 3])
        XCTAssertEqual(during?.verified, false)

        await transport.readBack.release(true)
        _ = try await deletion.value
        guard case .value(_, _) = await refreshes.next() else { return XCTFail("No settled timeline") }
        let remaining = try await count(repository)
        XCTAssertEqual(remaining, 2)
    }

    func testItemTheDeletionReadBackStillFindsReappears() async throws {
        let root = temporaryTestRoot("item-deletion-reappears")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2], refuses: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let resolved = try await selection(repository, ordinals: [0])
        var refreshes = await repository.timelineRefreshes(collection: .library(.shared)).makeAsyncIterator()
        do { try await repository.deleteItems(resolved); XCTFail("The item was not deleted") } catch RepositoryError.unconfirmed {}
        guard case .value(let provisional, false) = await refreshes.next() else { return XCTFail("No provisional timeline") }
        XCTAssertEqual(LibraryIndex(snapshot: provisional).totalCount, 1)
        guard case .value(let settled, _) = await refreshes.next() else { return XCTFail("No settled timeline") }
        XCTAssertEqual(LibraryIndex(snapshot: settled).totalCount, 2)
        let shown = try await shownIDs(repository)
        XCTAssertEqual(Set(shown?.ids ?? []), [1, 2])
    }

    func testFailedDeletionWritePublishesNoProvisionalTimeline() async throws {
        let root = temporaryTestRoot("item-deletion-failed-pending")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2], failsWrite: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let resolved = try await selection(repository, ordinals: [0])
        let refreshes = await repository.timelineRefreshes(collection: .library(.shared))
        do { try await repository.deleteItems(resolved); XCTFail("Expected failure") } catch {}
        let next = Task { var iterator = refreshes.makeAsyncIterator(); return await iterator.next() }
        try await Task.sleep(for: .milliseconds(50))
        next.cancel()
        let event = await next.value
        XCTAssertNil(event)
        let shown = try await shownIDs(repository)
        XCTAssertEqual(Set(shown?.ids ?? []), [1, 2])
    }

    func testItemsStillPresentAfterQueuedTaskReportFailureAndStillInvalidate() async throws {
        let root = temporaryTestRoot("item-deletion-refused")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2], refuses: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let resolved = try await selection(repository, ordinals: [0])
        do {
            try await repository.deleteItems(resolved)
            XCTFail("An item that remains must not be reported as deleted")
        } catch RepositoryError.unconfirmed(let message) {
            XCTAssertTrue(message.contains("1 of 1"))
        }
        var revisions = await repository.metadataCacheResets().makeAsyncIterator()
        let revision = await revisions.next()
        XCTAssertEqual(revision, 0, "Deletion invalidates in place without a reset")
        let after = try await count(repository)
        XCTAssertEqual(after, 2)
    }

    func testFailedWriteIsReportedAfterReconciliation() async throws {
        let root = temporaryTestRoot("item-deletion-failed")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2], failsWrite: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let resolved = try await selection(repository, ordinals: [0])
        do {
            try await repository.deleteItems(resolved)
            XCTFail("A failed write must be reported")
        } catch SynologyAPIError.unsupported(let message) {
            XCTAssertEqual(message, "Write failed")
        }
        var revisions = await repository.metadataCacheResets().makeAsyncIterator()
        let revision = await revisions.next()
        XCTAssertEqual(revision, 0, "Deletion invalidates in place without a reset")
    }

    func testAlbumOpenedEarlierStopsListingDeletedMember() async throws {
        let root = temporaryTestRoot("item-deletion-album")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2, 3])
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        let album = try await repository.verifiedTimelineSnapshot(collection: .album(54))
        XCTAssertEqual(LibraryIndex(snapshot: album).totalCount, 3)
        _ = try await count(repository)
        let resolved = try await selection(repository, ordinals: [0])
        try await repository.deleteItems(resolved)
        let after = try await repository.verifiedTimelineSnapshot(collection: .album(54))
        XCTAssertEqual(LibraryIndex(snapshot: after).totalCount, 2)
    }

    func testLocalFallbackInvalidatesOnlyTheDeletedItemsDay() async throws {
        let root = temporaryTestRoot("item-deletion-days")
        defer { try? FileManager.default.removeItem(at: root) }
        // Noon UTC on 2024-01-01, -02 and -03; Diff is unsupported, so deletion takes the local fallback.
        let times: [Int64: Int64] = [1: 1704110400, 2: 1704196800, 3: 1704283200]
        let transport = DeletionTransport(ids: [1, 2, 3], times: times)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        let initialCount = try await count(repository)
        XCTAssertEqual(initialCount, 3)
        let key = CollectionKey(namespace: await repository.metadataNamespace(for: .shared), collection: .library(.shared))
        let days = try [1, 2, 3].map { try CaptureDay(time: times[$0]!) }
        func generations() async throws -> [Int64?] {
            var result: [Int64?] = []
            for day in days { result.append(try await repository.store.metadataDayGeneration(key, day: day)) }
            return result
        }
        let before = try await generations()
        XCTAssertFalse(before.contains(nil))
        let resolved = try await selection(repository, ordinals: [1])
        XCTAssertEqual(resolved.items.map(\.id), [2])
        try await repository.deleteItems(resolved)
        let after = try await generations()
        XCTAssertEqual(after[0], before[0])
        XCTAssertEqual(after[2], before[2])
        XCTAssertEqual(after[1], before[1].map { $0 + 1 })
        let remaining = try await repository.verifiedTimelineSnapshot(collection: .library(.shared))
        XCTAssertEqual(LibraryIndex(snapshot: remaining).totalCount, 2)
    }

    func testDeletionDropsDeletedItemsFromSharedMapPins() async throws {
        let root = temporaryTestRoot("item-deletion-map")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2, 3], located: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        var scanned: Set<Int64> = []
        for await event in await repository.locationIndex(space: .shared) {
            if case .completed(let value, _) = event { scanned = Set(value.records.map(\.id)) }
        }
        XCTAssertEqual(scanned, [1, 2, 3])
        let changes = await repository.locationIndexChanges(space: .shared)
        let resolved = try await selection(repository, ordinals: [0])
        let deletedID = try XCTUnwrap(resolved.items.first?.id)
        try await repository.deleteItems(resolved)
        let pins = await withTaskGroup(of: Set<Int64>?.self) { group in
            group.addTask {
                for await event in changes {
                    if case .completed(let value, _) = event, !value.records.contains(where: { $0.id == deletedID }) {
                        return Set(value.records.map(\.id))
                    }
                }
                return nil
            }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        XCTAssertEqual(pins, Set([1, 2, 3]).subtracting([deletedID]))
    }
}
