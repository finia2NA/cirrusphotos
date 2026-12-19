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
    /// Members removed from every album.
    private var removedFromAlbums: Set<Int64> = []
    /// Read-back requests that succeed before the rest time out; nil never fails.
    private let readableLookups: Int?
    /// Album members that share an ID with a Shared Space item but are other photos, by capture time.
    private let otherAlbumPhotos: [Int64: Int64]
    /// Holds the read-back after the write while blocked.
    let readBack = TestReleaseGate<Bool>(released: [true])

    /// `times` places items on other days than 2024-01-01.
    init(ids: [Int64], times: [Int64: Int64] = [:], located: Bool = false, refuses: Bool = false, failsWrite: Bool = false,
         readableLookups: Int? = nil, otherAlbumPhotos: [Int64: Int64] = [:]) {
        existing = ids
        self.times = times
        self.located = located
        self.refuses = refuses
        self.failsWrite = failsWrite
        self.readableLookups = readableLookups
        self.otherAlbumPhotos = otherAlbumPhotos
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
        let inAlbum = request.collection.albumID != nil
        let inRange = try (inAlbum ? albumMembers : ordered).filter { id in
            let day = try CaptureDay(time: inAlbum ? albumTime(id) : time(id))
            return day >= request.oldestDay && day <= request.newestDay
        }
        return CollectionBatchResult(items: try inRange.dropFirst(request.offset).prefix(request.limit).map(inAlbum ? albumPhoto : photo),
                                     profile: fields)
    }
    /// Every item is a Shared Space item.
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        guard space == .shared else { return [] }
        if !deletions.isEmpty {
            lookups += 1
            try await readBack.wait(for: true)
            if let readableLookups, lookups > readableLookups { throw URLError(.timedOut) }
        }
        return try ids.filter(existing.contains).map(photo)
    }
    private func albumTime(_ id: Int64) -> Int64 { otherAlbumPhotos[id] ?? time(id) }
    private var albumMembers: [Int64] {
        Set(existing).union(otherAlbumPhotos.keys).subtracting(removedFromAlbums)
            .sorted { albumTime($0) != albumTime($1) ? albumTime($0) > albumTime($1) : $0 < $1 }
    }
    private func albumPhoto(_ id: Int64) throws -> PhotoItem {
        guard let time = otherAlbumPhotos[id] else { return try photo(id) }
        return try JSONDecoder().decode(PhotoItem.self, from: Data(#"""
        {"id":\#(id),"filename":"other.jpg","time":\#(time),"type":"photo","additional":{"thumbnail":{"unit_id":\#(id + 900),"cache_key":"o\#(id)","sm":"ready","m":"ready","xl":"ready"}}}
        """#.utf8))
    }
    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] {
        Array(albumMembers.map { DayTimelineEntry(id: $0, time: albumTime($0)) }.dropFirst(offset).prefix(limit))
    }
    func albumItems(ids: [Int64], albumID: Int64) async throws -> [PhotoItem] {
        try ids.filter(albumMembers.contains).map(albumPhoto)
    }
    func albums() async throws -> [AlbumSummary] { [AlbumSummary(id: 54, name: "Album", itemCount: albumMembers.count)] }
    func album(id: Int64) async throws -> AlbumSummary { AlbumSummary(id: id, name: "Album", itemCount: albumMembers.count) }
    func removeItems(_ itemIDs: [Int64], fromAlbum id: Int64) async throws { removedFromAlbums.formUnion(itemIDs) }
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
        let outcome = try await repository.deleteItems(resolved)
        let deleted = try outcome.result.get()
        XCTAssertEqual(deleted, 2)
        XCTAssertEqual(outcome.impact, ItemDeletionImpact(space: .shared, albumIDs: []))
        XCTAssertTrue(outcome.impact.affects(.favorites(.shared)))
        XCTAssertFalse(outcome.impact.affects(.library(.personal)))
        XCTAssertFalse(outcome.impact.affects(.album(54)), "An album whose cached pages do not list the items is unaffected")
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
        let deletion = Task { try await repository.deleteItems(resolved).result.get() }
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
        do { _ = try await repository.deleteItems(resolved).result.get(); XCTFail("The item was not deleted") } catch RepositoryError.unavailable {}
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
        do { _ = try await repository.deleteItems(resolved).result.get(); XCTFail("Expected failure") } catch {}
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
            _ = try await repository.deleteItems(resolved).result.get()
            XCTFail("An item that remains must not be reported as deleted")
        } catch RepositoryError.unavailable(let message) {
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
            _ = try await repository.deleteItems(resolved).result.get()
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
        _ = try await repository.deleteItems(resolved).result.get()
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
        _ = try await repository.deleteItems(resolved).result.get()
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
        _ = try await repository.deleteItems(resolved).result.get()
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

    /// The read-back takes one request per 100 items. A later one that fails leaves only its own
    /// items unread: the Map drops those already confirmed.
    func testLaterReadBackFailureKeepsEarlierConfirmations() async throws {
        let root = temporaryTestRoot("item-deletion-batches")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: Array(1...101), located: true, readableLookups: 1)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        let map = try await openSharedMap(repository)
        XCTAssertEqual(map.records.count, 101)
        let resolved = try await selection(repository, ordinals: Array(0..<101))
        let unread = try XCTUnwrap(resolved.items.last?.id)
        let outcome = try await repository.deleteItems(resolved)
        XCTAssertThrowsError(try outcome.result.get()) {
            guard case RepositoryError.unconfirmed? = $0 as? RepositoryError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(outcome.uncheckedIDs, [unread])
        XCTAssertEqual(outcome.remainingIDs, [])
        let lookups = await transport.lookups
        XCTAssertEqual(lookups, 2)
        let namespace = await repository.metadataNamespace(for: .shared)
        let pins = try await repository.store.metadataCachedLocations(namespace).map(\.id)
        XCTAssertEqual(pins, [unread])
    }

    /// Album member IDs do not name their space: while the read-back runs, only the album's copies
    /// of the deleted photos are hidden, not another photo with the same ID.
    func testDeletionHidesOnlyTheAlbumsCopiesOfTheDeletedPhotos() async throws {
        let root = temporaryTestRoot("item-deletion-album-identity")
        defer { try? FileManager.default.removeItem(at: root) }
        // Album 54 lists Shared items 2 and 3 and, under ID 1, another photo of 2024-01-03.
        let transport = DeletionTransport(ids: [1, 2, 3], otherAlbumPhotos: [1: 1704283200])
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        let libraryRefreshes = await repository.timelineRefreshes(collection: .library(.shared))
        let albumRefreshes = await repository.timelineRefreshes(collection: .album(54))
        defer { withExtendedLifetime((libraryRefreshes, albumRefreshes)) {} }
        for collection: PhotoCollectionDescriptor in [.library(.shared), .album(54)] {
            for section in try await repository.verifiedTimelineSnapshot(collection: collection).sections {
                for await _ in await repository.page(section, collection: collection) {}
            }
        }
        let resolved = try await selection(repository, ordinals: [0, 1])
        XCTAssertEqual(resolved.items.map(\.id), [1, 2])
        await transport.readBack.block(true)
        let deletion = Task { try await repository.deleteItems(resolved).result.get() }
        let readingBack = await waitUntil { await transport.lookups > 0 }
        XCTAssertTrue(readingBack)
        let day = try CaptureDay(time: 1704067200)
        let pending = await repository.pending.removals
        XCTAssertEqual(pending[.library(.shared)], [day: [1, 2]])
        XCTAssertEqual(pending[.album(54)], [day: [2]])

        await transport.readBack.release(true)
        _ = try await deletion.value
        let after = await repository.pending.removals
        XCTAssertTrue(after.isEmpty)
        let album = try await repository.verifiedTimelineSnapshot(collection: .album(54))
        XCTAssertEqual(LibraryIndex(snapshot: album).totalCount, 2)
    }

    /// A pending removal in the other space belongs to the write that set it, whether the
    /// deletion was accepted or failed.
    func testDeletionKeepsPendingRemovalsOfTheOtherSpace() async throws {
        for failsWrite in [false, true] {
            let root = temporaryTestRoot("item-deletion-other-space")
            defer { try? FileManager.default.removeItem(at: root) }
            let transport = DeletionTransport(ids: [1, 2, 3], failsWrite: failsWrite)
            let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
            let favorites = PhotoCollectionDescriptor.favorites(.personal)
            _ = try await repository.verifiedTimelineSnapshot(collection: favorites)
            let expected = [try CaptureDay(time: 1704067200): Set<Int64>([1])]
            await repository.setPendingRemovals([favorites: expected])
            let refreshes = await repository.timelineRefreshes(collection: .library(.shared))
            defer { withExtendedLifetime(refreshes) {} }
            let resolved = try await selection(repository, ordinals: [0])
            XCTAssertEqual(resolved.items.map(\.id), [1])
            _ = try await repository.deleteItems(resolved)
            let pending = await repository.pending.removals
            XCTAssertEqual(pending, [favorites: expected], "failsWrite=\(failsWrite)")
        }
    }

    /// The Shared Map's records once its scan completed, and a registered result of every pin,
    /// after the Library's pages cached the items' details.
    private func openSharedMap(_ repository: CachedPhotosRepository) async throws -> (records: Set<Int64>, result: PhotoCollectionDescriptor) {
        let library = try await repository.verifiedTimelineSnapshot(collection: .library(.shared))
        for section in library.sections {
            for await _ in await repository.page(section, collection: .library(.shared)) {}
        }
        var completed: LocationIndexValue?
        for await event in await repository.locationIndex(space: .shared) {
            if case .completed(let value, _) = event { completed = value }
        }
        let value = try XCTUnwrap(completed)
        let registration = try await repository.registerMapFilter(itemIDs: value.records.map(\.id), locationRevision: value.revision)
        return (Set(value.records.map(\.id)), registration.descriptor)
    }

    private func mapResultIDs(_ repository: CachedPhotosRepository, _ result: PhotoCollectionDescriptor) async -> [Int64]? {
        guard let timeline = await repository.metadata.latestTimelines[result] else { return nil }
        var ids: [Int64] = []
        for section in timeline.sections {
            for await event in await repository.page(section, collection: result, allowNetwork: false) {
                if case .value(let page, _) = event { ids.append(contentsOf: page.slots.map(\.itemID)) }
            }
        }
        return ids
    }

    /// Timing contract: once the NAS accepts a deletion the item leaves observed collections, and
    /// an open Map result's pages omit it through its source Library while its geometry stays.
    /// The Map's pins keep it until the read-back confirms the deletion, which then removes the
    /// pin and invalidates the result, so the app returns to the Map.
    func testMapKeepsDeletedItemUntilReadBackThenInvalidatesOpenResult() async throws {
        let root = temporaryTestRoot("item-deletion-map-timing")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2, 3], located: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let map = try await openSharedMap(repository)
        XCTAssertEqual(map.records, [1, 2, 3])
        var invalidations = await repository.mapFilterInvalidations().makeAsyncIterator()
        var refreshes = await repository.timelineRefreshes(collection: .library(.shared)).makeAsyncIterator()
        let resolved = try await selection(repository, ordinals: [0])
        XCTAssertEqual(resolved.items.map(\.id), [1])

        await transport.readBack.block(true)
        let deletion = Task { try await repository.deleteItems(resolved).result.get() }
        guard case .value(let provisional, false) = await refreshes.next() else { return XCTFail("No provisional timeline") }
        XCTAssertEqual(LibraryIndex(snapshot: provisional).totalCount, 2, "The Library drops the item when the NAS accepts the write")
        let readingBack = await waitUntil { await transport.lookups > 0 }
        XCTAssertTrue(readingBack)
        let pinsDuring = Set(await repository.locationRecords(.shared).keys)
        XCTAssertEqual(pinsDuring, [1, 2, 3], "Pins wait for the read-back")
        let resultDuring = await mapResultIDs(repository, map.result)
        XCTAssertEqual(resultDuring.map(Set.init), [2, 3], "The source Library's pending removal hides the item in the result")
        let geometryDuring = await repository.metadata.latestTimelines[map.result]
        XCTAssertEqual(geometryDuring.map { LibraryIndex(snapshot: $0).totalCount }, 3, "The result is still registered with its stored geometry")

        await transport.readBack.release(true)
        _ = try await deletion.value
        let invalidated = await invalidations.next()
        XCTAssertEqual(invalidated, map.result)
        let pinsAfter = Set(await repository.locationRecords(.shared).keys)
        XCTAssertEqual(pinsAfter, [2, 3])
        let resultAfter = await mapResultIDs(repository, map.result)
        XCTAssertNil(resultAfter, "The invalidated result is unregistered")
    }

    /// An item the read-back still finds keeps its pin, and the open Map result stays valid.
    func testRefusedDeletionKeepsPinAndMapResult() async throws {
        let root = temporaryTestRoot("item-deletion-map-refused")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2], located: true, refuses: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let map = try await openSharedMap(repository)
        let resolved = try await selection(repository, ordinals: [0])
        do { _ = try await repository.deleteItems(resolved).result.get(); XCTFail("The item was not deleted") } catch RepositoryError.unavailable {}
        let pins = Set(await repository.locationRecords(.shared).keys)
        XCTAssertEqual(pins, [1, 2])
        let result = await mapResultIDs(repository, map.result)
        XCTAssertEqual(result.map(Set.init), [1, 2])
    }

    /// Removing a photo from an album never removes it from the space's Map.
    func testAlbumRemovalKeepsSpaceMapPinsAndResult() async throws {
        let root = temporaryTestRoot("album-removal-map")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionTransport(ids: [1, 2, 3], located: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        _ = try await count(repository)
        let map = try await openSharedMap(repository)
        let before = await mapResultIDs(repository, map.result)
        XCTAssertEqual(before.map(Set.init), [1, 2, 3])
        let album = try await repository.verifiedTimelineSnapshot(collection: .album(54))
        let authority = await repository.selectionAuthority(collection: .album(54), snapshot: album)
        let snapshot = PhotoSelectionSnapshot(collection: .album(54), timeline: album,
            timelineFingerprint: LibraryIndex(snapshot: album).fingerprint,
            selectedOrdinals: IndexSet(integer: 0), knownItemIDsByOrdinal: [:], authority: authority)
        let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(snapshot)
        try await repository.removeItems(try XCTUnwrap(resolved), fromAlbum: 54)
        let after = try await repository.verifiedTimelineSnapshot(collection: .album(54))
        XCTAssertEqual(LibraryIndex(snapshot: after).totalCount, 2)
        let pins = Set(await repository.locationRecords(.shared).keys)
        XCTAssertEqual(pins, [1, 2, 3])
        let result = await mapResultIDs(repository, map.result)
        XCTAssertEqual(result.map(Set.init), [1, 2, 3])
    }
}
