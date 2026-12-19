import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache
@testable import CirrusPhotosApp

/// Two spaces and two owned albums with recorded requests. `failing` collections answer their
/// timeline with API 801, as Shared Space does for an account without access.
private actor DeletionScopeTransport: TestPhotosTransport {
    struct PageRequest: Hashable { let collection: String; let newestDay: CaptureDay; let oldestDay: CaptureDay }

    private var existing: [PhotoSpace: [Int64]]
    private let albums: [Int64: [Int64]]
    private let failing: Set<PhotoCollectionDescriptor>
    private let diffSpaces: Set<PhotoSpace>
    private var version: [PhotoSpace: Int64] = [.personal: 1, .shared: 1]
    private var deletedAt: [(space: PhotoSpace, version: Int64, ids: [Int64])] = []
    private(set) var timelineReads: [PhotoCollectionDescriptor] = []
    private(set) var pageReads: [PageRequest] = []
    private(set) var albumCatalogReads: [Int64] = []
    private(set) var albumItemReads: [Int64] = []
    private(set) var deletions: [PhotoSpace] = []
    /// The write fails after reaching the NAS, which deleted the items anyway.
    private var writeFails = false
    func failWrites() { writeFails = true }
    /// Items the NAS keeps although it accepts their deletion.
    private var kept: Set<Int64> = []
    func keep(_ ids: Set<Int64>) { kept = ids }
    /// Requests that time out once a deletion was sent.
    private var lookupsFail = false
    private var diffFails = false
    func failLookupsAfterDeletion() { lookupsFail = true }
    func failDiffAfterDeletion() { diffFails = true }
    private var personName = "Original"
    func renamePerson(to name: String) { personName = name }
    func collectionIndex(_ kind: CollectionIndexKind, space: PhotoSpace) async throws -> [CollectionIndexEntry] {
        guard kind == .person else { throw UnexpectedTransportCall("collectionIndex") }
        return [try CollectionIndexEntry.decoder(for: .person).decode(CollectionIndexEntry.self, from: Data(#"{"id":1,"name":"\#(personName)","item_count":1}"#.utf8))]
    }
    private var sharedAccess = SharedSpaceAccess.granted
    func setSharedAccess(_ access: SharedSpaceAccess) { sharedAccess = access }
    func userSettings() async throws -> PhotosUserSettings { PhotosUserSettings(sharedSpaceAccess: sharedAccess) }

    /// Noon UTC: 1, 2 on 2024-01-03, 3 on 2024-01-02, 4 on 2024-01-01; Shared items add 100.
    static let times: [Int64: Int64] = [1: 1704283200, 2: 1704283200, 3: 1704196800, 4: 1704110400]
    static func time(_ id: Int64) -> Int64 { times[id % 100]! }

    init(existing: [PhotoSpace: [Int64]], albums: [Int64: [Int64]], failing: Set<PhotoCollectionDescriptor>,
         diffSpaces: Set<PhotoSpace>) {
        self.existing = existing
        self.albums = albums
        self.failing = failing
        self.diffSpaces = diffSpaces
    }

    func resetRecords() {
        timelineReads = []; pageReads = []; albumCatalogReads = []; albumItemReads = []
    }

    private func space(of id: Int64) -> PhotoSpace { id > 100 ? .shared : .personal }
    private func ordered(_ ids: [Int64]) -> [Int64] {
        ids.sorted { Self.time($0) != Self.time($1) ? Self.time($0) > Self.time($1) : $0 < $1 }
    }
    private func present(_ id: Int64) -> Bool { existing[space(of: id)]?.contains(id) == true }
    private func photo(_ id: Int64) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(id).jpg","time":\(Self.time(id)),"type":"photo","additional":{"thumbnail":{"unit_id":\(id + 1000),"cache_key":"k\(id)","sm":"ready","m":"ready","xl":"ready"}}}
        """.utf8))
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        timelineReads.append(collection)
        if failing.contains(collection) { throw SynologyAPIError.api(801) }
        let ids: [Int64]
        switch collection {
        case .library(let space): ids = existing[space] ?? []
        case .favorites: ids = []
        default: throw UnexpectedTransportCall("collectionDayCatalog \(collection.rawValue)")
        }
        guard !ids.isEmpty else { return try CollectionDayCatalog(sections: [], completeness: .complete) }
        var counts: [CaptureDay: Int] = [:]
        for id in ids { counts[try CaptureDay(time: Self.time(id)), default: 0] += 1 }
        let days = counts.keys.sorted(by: >).map { TimelineDay(year: $0.year, month: $0.month, day: $0.day, itemCount: counts[$0]!) }
        return try CollectionDayCatalog(sections: [TimelineSection(offset: 0, limit: ids.count, list: days)], completeness: .complete)
    }

    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        pageReads.append(PageRequest(collection: request.collection.rawValue, newestDay: request.newestDay, oldestDay: request.oldestDay))
        if failing.contains(request.collection) { throw SynologyAPIError.api(801) }
        guard case .library(let space) = request.collection else { throw UnexpectedTransportCall("readCollectionBatch \(request.collection.rawValue)") }
        let inRange = try ordered(existing[space] ?? []).filter { id in
            let day = try CaptureDay(time: Self.time(id))
            return day >= request.oldestDay && day <= request.newestDay
        }
        return CollectionBatchResult(items: try inRange.dropFirst(request.offset).prefix(request.limit).map(photo), profile: fields)
    }

    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] {
        albumCatalogReads.append(albumID)
        let members = ordered((albums[albumID] ?? []).filter(present))
        return Array(members.map { DayTimelineEntry(id: $0, time: Self.time($0)) }.dropFirst(offset).prefix(limit))
    }

    func albumItems(ids: [Int64], albumID: Int64) async throws -> [PhotoItem] {
        albumItemReads.append(albumID)
        return try ids.filter { present($0) && albums[albumID]?.contains($0) == true }.map(photo)
    }

    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        if lookupsFail, !deletions.isEmpty { throw URLError(.timedOut) }
        return try ids.filter { existing[space]?.contains($0) == true }.map(photo)
    }

    func deleteItems(_ itemIDs: [Int64], space: PhotoSpace) async throws {
        deletions.append(space)
        existing[space]?.removeAll { itemIDs.contains($0) && !kept.contains($0) }
        version[space, default: 1] += 1
        deletedAt.append((space, version[space]!, itemIDs.filter { !kept.contains($0) }))
        if writeFails { throw URLError(.timedOut) }
    }

    func diffVersion(space: PhotoSpace) async throws -> DiffCursor {
        guard diffSpaces.contains(space) else { throw SynologyAPIError.api(space == .shared ? 801 : 103) }
        let current = version[space, default: 1]
        return DiffCursor(diffVersion: current, versionTime: current)
    }

    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        if diffFails, !deletions.isEmpty { throw URLError(.timedOut) }
        guard diffSpaces.contains(space) else { throw SynologyAPIError.api(space == .shared ? 801 : 103) }
        let current = version[space, default: 1]
        let deleted = deletedAt.filter { $0.space == space && $0.version > cursor.diffVersion }.flatMap(\.ids)
        return PhotoDiff(cursor: DiffCursor(diffVersion: current, versionTime: current), modifiedItemIDs: [], deletedItemIDs: deleted)
    }
}

final class ItemDeletionRefreshAppTests: XCTestCase {
    private static let dayA = try! CaptureDay(year: 2024, month: 1, day: 3)

    @MainActor
    private func readPages(_ repository: CachedPhotosRepository, _ snapshot: TimelineSnapshot?,
                           collection: PhotoCollectionDescriptor) async -> [[Int64]] {
        var shown: [[Int64]] = []
        for section in snapshot?.sections ?? [] {
            var ids: [Int64] = []
            for await event in await repository.page(section, collection: collection) {
                if case .value(let page, _) = event { ids = page.slots.map(\.itemID) }
            }
            shown.append(ids)
        }
        return shown
    }

    @MainActor
    private func resolve(_ model: LibraryModel, _ repository: CachedPhotosRepository,
                         collection: PhotoCollectionDescriptor, ordinals: IndexSet) async throws -> ResolvedPhotoSelection {
        let timeline = try XCTUnwrap(model.snapshots[collection])
        let authority = await repository.selectionAuthority(collection: collection, snapshot: timeline)
        let snapshot = PhotoSelectionSnapshot(collection: collection, timeline: timeline,
                                              timelineFingerprint: LibraryIndex(snapshot: timeline).fingerprint,
                                              selectedOrdinals: ordinals, knownItemIDsByOrdinal: [:], authority: authority)
        let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(snapshot)
        return try XCTUnwrap(resolved)
    }

    @MainActor
    private func confirmDeletion(_ model: LibraryModel, _ selection: ResolvedPhotoSelection, collection: PhotoCollectionDescriptor) {
        model.itemDeletion = ItemDeletion(count: selection.items.count, collection: collection,
                                          selection: selection, loading: false)
        model.confirmItemDeletion()
    }

    /// A Personal deletion re-reads only what it touched: the Personal timelines, the album that
    /// listed the item and the item's day. A Shared Library that failed earlier is not retried,
    /// and the untouched album and days are not read again.
    @MainActor
    func testPersonalDeletionReadsOnlyAffectedCollectionsAndDays() async throws {
        let root = temporaryTestRoot("deletion-scope")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionScopeTransport(existing: [.personal: [1, 2, 3, 4]], albums: [10: [1, 3], 20: [4]],
                                               failing: [.library(.shared)], diffSpaces: [.personal])
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let model = LibraryModel(repository: repository)
        await model.load()
        for collection: PhotoCollectionDescriptor in [.library(.shared), .album(10), .album(20)] {
            model.ensureCollectionLoaded(collection)
        }
        let opened = await waitUntil {
            model.error(for: .library(.shared)) != nil
                && model.timelineVerifications[.album(10)] == true && model.timelineVerifications[.album(20)] == true
                && model.timelineVerifications[.library(.personal)] == true
        }
        XCTAssertTrue(opened)
        let library = await readPages(repository, model.snapshots[.library(.personal)], collection: .library(.personal))
        XCTAssertEqual(library, [[1, 2], [3], [4]])
        let album10 = await readPages(repository, model.snapshots[.album(10)], collection: .album(10))
        XCTAssertEqual(album10, [[1], [3]])
        let album20 = await readPages(repository, model.snapshots[.album(20)], collection: .album(20))
        XCTAssertEqual(album20, [[4]])
        await transport.resetRecords()

        let selection = try await resolve(model, repository, collection: .library(.personal), ordinals: [0])
        XCTAssertEqual(selection.items.map(\.id), [1])
        confirmDeletion(model, selection, collection: .library(.personal))

        let updated = await waitUntil {
            LibraryIndex(snapshot: model.snapshots[.library(.personal)] ?? TimelineSnapshot(sections: [])).totalCount == 3
                && model.timelineVerifications[.library(.personal)] == true
                && LibraryIndex(snapshot: model.snapshots[.album(10)] ?? TimelineSnapshot(sections: [])).totalCount == 1
                && model.timelineVerifications[.album(10)] == true
        }
        XCTAssertTrue(updated, "Affected Personal and album timelines update in place")
        let deletions = await transport.deletions
        XCTAssertEqual(deletions, [.personal])
        let readsAfterDeletion = await transport.timelineReads
        XCTAssertTrue(readsAfterDeletion.contains(.library(.personal)))
        let albumReads = await transport.albumCatalogReads
        XCTAssertTrue(albumReads.contains(10), "The album that listed the deleted item is read again")

        let sharedRetried = await waitUntil(timeout: .milliseconds(500)) {
            await transport.timelineReads.contains(.library(.shared))
        }
        let allReads = await transport.timelineReads
        XCTAssertFalse(sharedRetried, "An unrelated Shared Library that failed earlier is not retried: \(allReads.map(\.rawValue))")
        let controlAlbumReads = await transport.albumCatalogReads
        XCTAssertFalse(controlAlbumReads.contains(20), "An untouched album is not read again")

        await transport.resetRecords()
        let libraryAfter = await readPages(repository, model.snapshots[.library(.personal)], collection: .library(.personal))
        XCTAssertEqual(libraryAfter, [[2], [3], [4]])
        let pageReads = await transport.pageReads
        XCTAssertFalse(pageReads.isEmpty)
        XCTAssertTrue(pageReads.allSatisfy { $0.newestDay == Self.dayA && $0.oldestDay == Self.dayA }, "Only the deleted item's day is read again: \(pageReads)")
        let album10After = await readPages(repository, model.snapshots[.album(10)], collection: .album(10))
        XCTAssertEqual(album10After, [[3]])
        let album20After = await readPages(repository, model.snapshots[.album(20)], collection: .album(20))
        XCTAssertEqual(album20After, [[4]])
        let albumItemReads = await transport.albumItemReads
        XCTAssertFalse(albumItemReads.contains(20), "The untouched album's pages stay verified")
        let metadataResets = model.metadataInvalidationRevision
        XCTAssertEqual(metadataResets, 0, "Deletion updates in place without a metadata reset")
    }

    /// The reverse direction: a Shared deletion does not retry a Personal collection that failed.
    @MainActor
    func testSharedDeletionDoesNotRetryFailedPersonalCollection() async throws {
        let root = temporaryTestRoot("deletion-scope-shared")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionScopeTransport(existing: [.personal: [1, 2, 3, 4], .shared: [101, 102, 103]], albums: [:],
                                               failing: [.favorites(.personal)], diffSpaces: [.personal])
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let model = LibraryModel(repository: repository)
        await model.load()
        model.ensureCollectionLoaded(.library(.shared))
        let opened = await waitUntil {
            model.error(for: .favorites(.personal)) != nil && model.timelineVerifications[.library(.shared)] == true
        }
        XCTAssertTrue(opened)
        _ = await readPages(repository, model.snapshots[.library(.shared)], collection: .library(.shared))
        await transport.resetRecords()

        let selection = try await resolve(model, repository, collection: .library(.shared), ordinals: [0])
        XCTAssertEqual(selection.items.map(\.id), [101])
        confirmDeletion(model, selection, collection: .library(.shared))
        let updated = await waitUntil {
            LibraryIndex(snapshot: model.snapshots[.library(.shared)] ?? TimelineSnapshot(sections: [])).totalCount == 2
                && model.timelineVerifications[.library(.shared)] == true
        }
        XCTAssertTrue(updated)
        let retried = await waitUntil(timeout: .milliseconds(500)) {
            let reads = await transport.timelineReads
            return reads.contains(.favorites(.personal)) || reads.contains(.library(.personal))
        }
        let personalReads = await transport.timelineReads
        XCTAssertFalse(retried, "Personal timelines are not read again after a Shared deletion: \(personalReads.map(\.rawValue))")
    }

    @MainActor
    private func openWithFailingShared(_ transport: DeletionScopeTransport, root: URL) async throws -> (LibraryModel, CachedPhotosRepository) {
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let model = LibraryModel(repository: repository)
        await model.load()
        model.ensureCollectionLoaded(.library(.shared))
        let opened = await waitUntil {
            model.error(for: .library(.shared)) != nil && model.timelineVerifications[.library(.personal)] == true
        }
        XCTAssertTrue(opened)
        _ = await readPages(repository, model.snapshots[.library(.personal)], collection: .library(.personal))
        await transport.resetRecords()
        return (model, repository)
    }

    /// Refresh reads the Shared Space permission again when the Shared timeline is still refused.
    @MainActor
    func testRefreshRechecksSharedSpaceAccess() async throws {
        let root = temporaryTestRoot("shared-access-refresh")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionScopeTransport(existing: [.personal: [1, 2, 3, 4]], albums: [:],
                                               failing: [.library(.shared)], diffSpaces: [.personal])
        await transport.setSharedAccess(.noAccess)
        let (model, _) = try await openWithFailingShared(transport, root: root)
        let denied = await waitUntil { model.sharedSpaceUnavailable }
        XCTAssertTrue(denied)

        await transport.setSharedAccess(.granted)
        await model.refresh()
        let restored = await waitUntil { !model.sharedSpaceUnavailable }
        XCTAssertTrue(restored, "Folder-only access after a refresh no longer reads as no access")

        await transport.setSharedAccess(.noAccess)
        await model.refresh()
        let deniedAgain = await waitUntil { model.sharedSpaceUnavailable }
        XCTAssertTrue(deniedAgain)
    }

    /// Refresh re-runs the open People, Subjects, Tags or Places list, which then replaces the
    /// cached one, also in a Shared Space without a change feed.
    @MainActor
    func testRefreshReloadsTheOpenIndexInPlace() async throws {
        let root = temporaryTestRoot("index-refresh")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionScopeTransport(existing: [.personal: [1, 2, 3, 4]], albums: [:],
                                               failing: [.library(.shared)], diffSpaces: [.personal])
        let (model, repository) = try await openWithFailingShared(transport, root: root)
        for space in PhotoSpace.allCases { for await _ in await repository.collectionIndex(.person, space: space) {} }
        let revision = model.collectionIndexRevision
        await transport.renamePerson(to: "Updated")
        await model.refresh()
        XCTAssertGreaterThan(model.collectionIndexRevision, revision, "the open list is requested again")
        XCTAssertEqual(model.metadataInvalidationRevision, 0, "nothing shown is cleared")
        for space in PhotoSpace.allCases {
            var names: [String?] = []
            for await event in await repository.collectionIndex(.person, space: space) {
                if case .value(let list, _) = event { names.append(list.first?.name) }
            }
            XCTAssertEqual(names, ["Original", "Updated"], "\(space)")
        }
    }

    /// A write that fails after it may have reached the NAS still reconciles and reloads its space.
    @MainActor
    func testFailedDeletionWriteStillReloadsItsSpaceOnly() async throws {
        let root = temporaryTestRoot("deletion-scope-failed")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionScopeTransport(existing: [.personal: [1, 2, 3, 4]], albums: [:],
                                               failing: [.library(.shared)], diffSpaces: [.personal])
        let (model, repository) = try await openWithFailingShared(transport, root: root)
        await transport.failWrites()
        let selection = try await resolve(model, repository, collection: .library(.personal), ordinals: [0])
        confirmDeletion(model, selection, collection: .library(.personal))
        let updated = await waitUntil {
            LibraryIndex(snapshot: model.snapshots[.library(.personal)] ?? TimelineSnapshot(sections: [])).totalCount == 3
                && model.timelineVerifications[.library(.personal)] == true
        }
        XCTAssertTrue(updated, "The deleted item leaves the Library although the write reported a failure")
        let failed = await waitUntil { model.activity.entries.first { $0.kind == .deleteItems }?.phase.needsAttention == true }
        XCTAssertTrue(failed)
        let sharedRetried = await waitUntil(timeout: .milliseconds(500)) {
            await transport.timelineReads.contains(.library(.shared))
        }
        XCTAssertFalse(sharedRetried)
    }

    /// Deletes photos 1 and 2 of a Personal Library [1, 2, 3] whose album 10 lists 1 and 3, and
    /// returns the settled Activity entry. Every collection was read and verified before.
    @MainActor
    private func deleteFirstTwo(_ transport: DeletionScopeTransport, root: URL) async throws
        -> (model: LibraryModel, repository: CachedPhotosRepository, entry: ActivityEntry?) {
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let model = LibraryModel(repository: repository)
        await model.load()
        model.ensureCollectionLoaded(.album(10))
        let opened = await waitUntil {
            model.timelineVerifications[.album(10)] == true && model.timelineVerifications[.library(.personal)] == true
        }
        XCTAssertTrue(opened)
        let library = await readPages(repository, model.snapshots[.library(.personal)], collection: .library(.personal))
        XCTAssertEqual(library, [[1, 2], [3]])
        let album = await readPages(repository, model.snapshots[.album(10)], collection: .album(10))
        XCTAssertEqual(album, [[1], [3]])
        let selection = try await resolve(model, repository, collection: .library(.personal), ordinals: [0, 1])
        XCTAssertEqual(selection.items.map(\.id), [1, 2])
        confirmDeletion(model, selection, collection: .library(.personal))
        let settled = await waitUntil { !model.activity.history.isEmpty }
        XCTAssertTrue(settled)
        return (model, repository, model.activity.entries.first { $0.kind == .deleteItems })
    }

    private static func fixture(diff: Set<PhotoSpace> = []) -> DeletionScopeTransport {
        DeletionScopeTransport(existing: [.personal: [1, 2, 3]], albums: [10: [1, 3]], failing: [], diffSpaces: diff)
    }

    @MainActor
    private func verifiedPages(_ repository: CachedPhotosRepository, _ collection: PhotoCollectionDescriptor) async throws -> [[Int64]] {
        let timeline = try await repository.verifiedTimelineSnapshot(collection: collection)
        return await readPages(repository, timeline, collection: collection)
    }

    /// An accepted deletion whose read-back times out may have taken effect: Activity says so, and
    /// an album that listed one of the photos is read again before it counts as verified.
    @MainActor
    func testUnreadableDeletionResultIsUnconfirmedAndWithdrawsTheAlbum() async throws {
        let root = temporaryTestRoot("deletion-unread")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = Self.fixture()
        await transport.keep([2])
        await transport.failLookupsAfterDeletion()
        let (model, repository, entry) = try await deleteFirstTwo(transport, root: root)
        XCTAssertEqual(entry?.phase, .unconfirmed)
        XCTAssertEqual(entry?.failedItems.map(\.photoID), [1, 2])
        XCTAssertEqual(entry?.failedItems.map(\.message), ["Could not be checked", "Could not be checked"])
        XCTAssertEqual(model.activity.history.first?.outcome, .unconfirmed)
        let library = try await verifiedPages(repository, .library(.personal))
        XCTAssertEqual(library, [[2], [3]])
        let album = try await verifiedPages(repository, .album(10))
        XCTAssertEqual(album, [[3]])
        let deletions = await transport.deletions
        XCTAssertEqual(deletions.count, 1, "A deletion is never sent again")
    }

    /// Only the photo that is still on the NAS needs attention; the deleted one is recorded as done.
    @MainActor
    func testPartialDeletionReportsOnlyTheRemainingPhoto() async throws {
        let root = temporaryTestRoot("deletion-partial")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = Self.fixture()
        await transport.keep([2])
        let (model, _, entry) = try await deleteFirstTwo(transport, root: root)
        XCTAssertEqual(entry?.phase, .failed, "The read-back found the photo, so the outcome is known")
        XCTAssertEqual(entry?.failedItems.map(\.photoID), [2])
        XCTAssertNil(entry?.retry)
        let record = try XCTUnwrap(model.activity.history.first)
        XCTAssertEqual(record.outcome, .partial(failed: 1))
        XCTAssertEqual(record.items.map(\.photoID), [1])
        XCTAssertEqual(record.failedItems.map(\.photoID), [2])
        XCTAssertEqual(record.title, "Deleted 1 of 2 items")
        XCTAssertEqual(record.failedItems.map(\.message), ["Still on the NAS"])
    }

    /// A write error still lists only the photos the read-back found.
    @MainActor
    func testFailedWriteListsOnlyTheRemainingPhoto() async throws {
        let root = temporaryTestRoot("deletion-write-partial")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = Self.fixture()
        await transport.keep([2])
        await transport.failWrites()
        let (_, _, entry) = try await deleteFirstTwo(transport, root: root)
        XCTAssertEqual(entry?.phase, .failed)
        XCTAssertEqual(entry?.failedItems.map(\.photoID), [2])
    }

    /// Without a read-back even a failed write may have deleted the photos.
    @MainActor
    func testFailedWriteWithoutReadBackIsUnconfirmed() async throws {
        let root = temporaryTestRoot("deletion-write-unread")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = Self.fixture()
        await transport.failWrites()
        await transport.failLookupsAfterDeletion()
        let (_, _, entry) = try await deleteFirstTwo(transport, root: root)
        XCTAssertEqual(entry?.phase, .unconfirmed)
        XCTAssertEqual(entry?.failedItems.map(\.photoID), [1, 2])
    }

    /// A change feed that cannot be read does not undo a confirmed deletion: Activity reports it
    /// as done, and the album that listed the photo is still read again.
    @MainActor
    func testConfirmedDeletionSucceedsWhenTheChangeFeedFails() async throws {
        let root = temporaryTestRoot("deletion-diff-fails")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = Self.fixture(diff: [.personal])
        await transport.failDiffAfterDeletion()
        let (model, repository, entry) = try await deleteFirstTwo(transport, root: root)
        XCTAssertNil(entry, "A succeeded change leaves the Activity tab")
        XCTAssertEqual(model.activity.history.first?.outcome, .succeeded)
        let album = try await verifiedPages(repository, .album(10))
        XCTAssertEqual(album, [[3]])
    }

    /// Refresh still restarts every opened collection, including one that failed before.
    @MainActor
    func testRefreshRetriesEveryOpenedCollection() async throws {
        let root = temporaryTestRoot("deletion-scope-refresh")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DeletionScopeTransport(existing: [.personal: [1, 2, 3, 4]], albums: [:],
                                               failing: [.library(.shared)], diffSpaces: [.personal])
        let (model, _) = try await openWithFailingShared(transport, root: root)
        await model.refresh()
        let retried = await waitUntil { await transport.timelineReads.contains(.library(.shared)) }
        XCTAssertTrue(retried, "Refresh retries the Shared Library")
        let personal = await waitUntil { await transport.timelineReads.contains(.library(.personal)) }
        XCTAssertTrue(personal)
    }
}
