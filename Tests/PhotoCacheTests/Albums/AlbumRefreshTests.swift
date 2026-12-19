import Foundation
import SynologyAPI
import XCTest
@testable import PhotoCache

/// One owned album whose members and version the test edits, with a working, empty Diff feed.
private actor AlbumRefreshTransport: TestPhotosTransport {
    private let lists = TestReleaseGate<String>(released: ["list"])
    private var members: [Int64] = [1]
    private var version: Int64 = 1
    private(set) var catalogReads = 0
    private(set) var listReads = 0
    func edit(_ ids: [Int64]) { members = ids; version += 1 }
    func blockList() async { await lists.block("list") }
    func releaseList() async { await lists.release("list") }

    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { .init(diffVersion: 1, versionTime: 1) }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        .init(cursor: cursor, modifiedItemIDs: [], deletedItemIDs: [])
    }
    func albums() async throws -> [AlbumSummary] {
        listReads += 1
        let list = [AlbumSummary(id: 7, name: "Trip", itemCount: members.count, type: "normal", ownerUserID: 1, version: version)]
        try await lists.wait(for: "list")
        return list
    }
    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] {
        catalogReads += 1
        return members.map { DayTimelineEntry(id: $0, time: 1_704_067_200) }
    }
}

final class AlbumRefreshTests: XCTestCase {
    private let album = PhotoCollectionDescriptor.album(7)

    private func makeRepository(_ transport: AlbumRefreshTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
    }

    func testRefreshRereadsAnAlbumReadEarlierThisRun() async throws {
        let root = temporaryTestRoot("album-refresh")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AlbumRefreshTransport()
        let repository = try makeRepository(transport, root: root)
        let before = try await repository.verifiedTimelineSnapshot(collection: album)
        XCTAssertEqual(before.sections.first?.list.first?.itemCount, 1)

        await transport.edit([1, 2])
        try await repository.refreshMetadata()

        let after = try await repository.verifiedTimelineSnapshot(collection: album)
        XCTAssertEqual(after.sections.first?.list.first?.itemCount, 2)
    }

    /// The day count stays equal, so only a page invalidation can tell an open album.
    func testRefreshUpdatesAnAlbumDayWhoseMembersWereReplaced() async throws {
        let root = temporaryTestRoot("album-refresh-swap")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AlbumRefreshTransport()
        let repository = try makeRepository(transport, root: root)
        let snapshot = try await repository.verifiedTimelineSnapshot(collection: album)
        let address = try DayPageAddress(section: XCTUnwrap(snapshot.sections.first), collection: album)
        let observation = await repository.observeMetadataChanges(collection: album)

        await transport.edit([2])
        try await repository.refreshMetadata()
        _ = await repository.takeMetadataChanges(observation.id)
        _ = try await repository.verifiedTimelineSnapshot(collection: album)

        let page = try await repository.store.metadataPage(address, namespace: repository.metadataNamespace(for: album), currentRun: repository.runID)
        XCTAssertEqual(page?.slots.map(\.itemID), [2])
        let change = await repository.takeMetadataChanges(observation.id)
        XCTAssertEqual(change?.days, [address.day], "The open album reads the changed day again")

        try await repository.refreshMetadata()
        _ = try await repository.verifiedTimelineSnapshot(collection: album)
        let unchanged = await repository.takeMetadataChanges(observation.id)
        XCTAssertNil(unchanged, "An unchanged album leaves its open pages alone")
    }

    /// Refresh restarts the album list and every open album at once. The list's versions prove
    /// unchanged albums, so an album waits for the running list instead of scanning its members.
    func testRefreshProvesAnUnchangedAlbumByTheRunningListRead() async throws {
        let root = temporaryTestRoot("album-refresh-version")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AlbumRefreshTransport()
        let repository = try makeRepository(transport, root: root)
        for await _ in await repository.albums() {}
        _ = try await repository.verifiedTimelineSnapshot(collection: album)

        try await repository.refreshMetadata()
        await transport.blockList()
        let list = Task { for await _ in await repository.albums() {} }
        let listing = await waitUntil { await transport.listReads == 2 }
        XCTAssertTrue(listing)
        let timeline = Task { [album] in try await repository.verifiedTimelineSnapshot(collection: album) }
        let scanned = await waitUntil(timeout: .milliseconds(200)) { await transport.catalogReads > 1 }
        XCTAssertFalse(scanned)
        await transport.releaseList()
        await list.value
        _ = try await timeline.value

        let reads = await transport.catalogReads
        XCTAssertEqual(reads, 1)
    }

    func testRefreshWithdrawsOwnedAndIncomingAlbumCatalogsOfTheAccountOnly() async throws {
        let root = temporaryTestRoot("album-refresh-scopes")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try DiskCache(root: root, budget: 10_000_000)
        try await store.initializeMetadataStore()
        let day = try CaptureDay(year: 2024, month: 1, day: 1)
        let catalog = try CollectionDayCatalog(days: [.init(day: day, count: 1)], completeness: .complete)
        func key(_ account: String, _ collection: PhotoCollectionDescriptor) -> CollectionKey {
            .init(namespace: .init(account: account, scope: collection.contentScope), collection: collection)
        }
        let incoming = PhotoCollectionDescriptor.incomingAlbum(ownerID: 2, albumID: 7)
        let keys = [key("account", album), key("account", incoming), key("account", .library(.shared)), key("other", album)]
        for key in keys {
            try await store.storeMetadataCatalog(catalog, key: key, validatedRun: "run", admission: store.metadataAdmission(key.namespace))
        }

        let personal = MetadataNamespace(account: "account", scope: .space(.personal))
        try await store.withdrawSummaryValidation(namespace: personal, admission: store.metadataAdmission(personal))

        var validated: [Bool] = []
        for key in keys { validated.append(try await store.metadataCatalog(key)?.validatedRun == "run") }
        XCTAssertEqual(validated, [false, false, true, true])
    }
}
