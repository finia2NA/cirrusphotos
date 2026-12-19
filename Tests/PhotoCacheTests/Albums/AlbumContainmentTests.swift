import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

final class AlbumContainmentTests: XCTestCase {
    private let credentials = SynologyCredentials(username: "containment-test", password: "unused")
    private let section = TimelineSection(offset: 0, limit: 3, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 3)])

    private func item(_ id: Int64, filename: String = "photo.jpg") throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data(#"{"id":\#(id),"time":1704110400,"type":"photo","filename":"\#(filename)","additional":{"thumbnail":{"unit_id":\#(id),"cache_key":"\#(id)_rev"}}}"#.utf8))
    }

    private func selection(_ ids: [Int64], known: [Int64]? = nil) -> PhotoSelectionSnapshot {
        let timeline = TimelineSnapshot(sections: [section])
        let known = known ?? ids
        return PhotoSelectionSnapshot(collection: .library(.personal), timeline: timeline,
            timelineFingerprint: LibraryIndex(snapshot: timeline).fingerprint,
            selectedOrdinals: IndexSet(0..<ids.count),
            knownItemIDsByOrdinal: Dictionary(uniqueKeysWithValues: known.enumerated().map { ($0.offset, $0.element) }))
    }

    func testOnlyAlbumsWhoseCachedMembersMatchTheWholeSelectionContainIt() async throws {
        let root = temporaryTestRoot("album-containment")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: ContainmentNoNetworkTransport())
        try await seedMetadataPage([item(1), item(2), item(3)], section: section, repository: repository)
        let full = PhotoCollectionDescriptor.album(10)
        let partial = PhotoCollectionDescriptor.album(11)
        let differentItem = PhotoCollectionDescriptor.album(12)
        let uncached = PhotoCollectionDescriptor.album(13)
        try await seedMetadataPage([item(1), item(2), item(3)], section: section, repository: repository, collection: full)
        let partialSection = TimelineSection(offset: 0, limit: 2, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 2)])
        try await seedMetadataPage([item(1), item(3)], section: partialSection, repository: repository, collection: partial)
        try await seedMetadataPage([item(1), item(2, filename: "other.jpg"), item(3)], section: section, repository: repository, collection: differentItem)

        let targets = [full, partial, differentItem, uncached]
        let contained = await repository.cachedContainment(of: selection([1, 2]), in: targets)
        XCTAssertEqual(contained, [full])
        let first = await repository.cachedContainment(of: selection([1]), in: targets)
        XCTAssertEqual(first, [full, partial, differentItem])
    }

    func testAStackIsContainedOnlyWithAllItsFiles() async throws {
        let root = temporaryTestRoot("album-containment-stack")
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = [try item(1, filename: "A.JPG"), try item(2, filename: "A.ARW")]
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root,
                                                    transport: ContainmentAlbumTransport(photos: photos, members: []))
        let library = PhotoCollectionDescriptor.library(.personal)
        let timeline = try await repository.verifiedTimelineSnapshot(collection: library)
        for await _ in await repository.page(timeline.sections[0], collection: library) {}
        let one = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 1)])
        let two = TimelineSection(offset: 0, limit: 2, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 2)])
        let shownOnly = PhotoCollectionDescriptor.album(11), whole = PhotoCollectionDescriptor.album(12)
        try await seedMetadataPage([photos[1]], section: one, repository: repository, collection: shownOnly)
        try await seedMetadataPage(photos, section: two, repository: repository, collection: whole)

        let stack = try await stackSelection(shown: 2, hidden: [1], order: [1, 2], source: library,
                                             timeline: timeline, repository: repository)
        let contained = await repository.cachedContainment(of: stack, in: [shownOnly, whole])
        XCTAssertEqual(contained, [whole])
        // Without the registration the stack's files are unknown.
        let unknown = PhotoSelectionSnapshot(collection: stack.collection, timeline: stack.timeline,
            timelineFingerprint: stack.timelineFingerprint, selectedOrdinals: stack.selectedOrdinals,
            knownItemIDsByOrdinal: stack.knownItemIDsByOrdinal)
        let unanswered = await repository.cachedContainment(of: unknown, in: [shownOnly, whole])
        XCTAssertTrue(unanswered.isEmpty)
    }

    func testUnloadedSelectedItemsGiveNoAnswer() async throws {
        let root = temporaryTestRoot("album-containment-unloaded")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: ContainmentNoNetworkTransport())
        try await seedMetadataPage([item(1), item(2), item(3)], section: section, repository: repository)
        try await seedMetadataPage([item(1), item(2), item(3)], section: section, repository: repository, collection: .album(10))
        let contained = await repository.cachedContainment(of: selection([1, 2], known: [1]), in: [.album(10)])
        XCTAssertTrue(contained.isEmpty)
    }

    func testConfirmedAddIsContainedFromTheCacheAlone() async throws {
        let root = temporaryTestRoot("album-containment-add")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = ContainmentAlbumTransport(photos: [try item(1), try item(2)], members: [1])
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: transport)
        let library = PhotoCollectionDescriptor.library(.personal)
        let timeline = try await repository.verifiedTimelineSnapshot(collection: library)
        var ids: [Int64] = []
        for await event in await repository.page(timeline.sections[0], collection: library) {
            if case .value(let page, true) = event { ids = page.slots.map(\.itemID) }
        }
        XCTAssertEqual(Set(ids), [1, 2])
        let authority = await repository.selectionAuthority(collection: library, snapshot: timeline)
        let captured = PhotoSelectionSnapshot(collection: library, timeline: timeline,
            timelineFingerprint: LibraryIndex(snapshot: timeline).fingerprint, selectedOrdinals: IndexSet(0..<ids.count),
            knownItemIDsByOrdinal: Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.offset, $0.element) }), authority: authority)
        let before = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertTrue(before.isEmpty)
        let receipt = await SelectionItemResolver(repository: repository).resolveWithReceipt(captured)
        try await repository.addMissingItems(try XCTUnwrap(receipt), toAlbum: 10)
        let written = await transport.written
        XCTAssertEqual(written, [2])
        let readsAfterAdd = await transport.pageReads
        let contained = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertEqual(contained, [.album(10)])
        let reads = await transport.pageReads
        XCTAssertEqual(reads, readsAfterAdd)
    }

    /// Resolves the whole Personal Library day of `transport` as a selection.
    private func librarySelection(_ repository: CachedPhotosRepository) async throws -> ResolvedPhotoSelection {
        let library = PhotoCollectionDescriptor.library(.personal)
        let timeline = try await repository.verifiedTimelineSnapshot(collection: library)
        var ids: [Int64] = []
        for await event in await repository.page(timeline.sections[0], collection: library) {
            if case .value(let page, true) = event { ids = page.slots.map(\.itemID) }
        }
        let authority = await repository.selectionAuthority(collection: library, snapshot: timeline)
        let captured = PhotoSelectionSnapshot(collection: library, timeline: timeline,
            timelineFingerprint: LibraryIndex(snapshot: timeline).fingerprint, selectedOrdinals: IndexSet(0..<ids.count),
            knownItemIDsByOrdinal: Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.offset, $0.element) }), authority: authority)
        let receipt = await SelectionItemResolver(repository: repository).resolveWithReceipt(captured)
        return try XCTUnwrap(receipt)
    }

    func testConfirmedAddIsContainedBeforeItsReadBack() async throws {
        let root = temporaryTestRoot("album-containment-pending-add")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = ContainmentAlbumTransport(photos: [try item(1), try item(2)], members: [1])
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: transport)
        let resolved = try await librarySelection(repository)
        var changes = await repository.photoItemChanges().makeAsyncIterator()
        await transport.readBack.block(true)
        let add = Task { try await repository.addMissingItems(resolved, toAlbum: 10) }
        let readingBack = await waitUntil { await transport.scansAfterAdd > 0 }
        XCTAssertTrue(readingBack)
        let change = await changes.next()
        XCTAssertEqual(change?.scope, .album(10))
        XCTAssertEqual(change?.membershipChanged, true)
        let during = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertEqual(during, [.album(10)])
        await transport.readBack.release(true)
        try await add.value
        let after = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertEqual(after, [.album(10)])
        let pending = await repository.pendingAdditionIDs(.album(10))
        XCTAssertTrue(pending.isEmpty, "The read pages settle the expected members")
    }

    func testFailedAddIsNotContained() async throws {
        let root = temporaryTestRoot("album-containment-failed-add")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = ContainmentAlbumTransport(photos: [try item(1), try item(2)], members: [1])
        await transport.configure(failAdd: true)
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: transport)
        let resolved = try await librarySelection(repository)
        do { try await repository.addMissingItems(resolved, toAlbum: 10); XCTFail("Expected failure") } catch {}
        let contained = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertTrue(contained.isEmpty)
    }

    func testAnItemTheScanDoesNotListIsNotContained() async throws {
        let root = temporaryTestRoot("album-containment-unlisted")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = ContainmentAlbumTransport(photos: [try item(1), try item(2)], members: [1])
        await transport.configure(ignoreAdd: true)
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: transport)
        let resolved = try await librarySelection(repository)
        try await repository.addMissingItems(resolved, toAlbum: 10)
        let contained = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertTrue(contained.isEmpty)
        let pending = await repository.pendingAdditionIDs(.album(10))
        XCTAssertFalse(pending.contains(2))
    }

    func testPendingRemovalMeansTheAlbumDoesNotContainTheSelection() async throws {
        let root = temporaryTestRoot("album-containment-pending-removal")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: ContainmentNoNetworkTransport())
        try await seedMetadataPage([item(1), item(2), item(3)], section: section, repository: repository)
        try await seedMetadataPage([item(1), item(2), item(3)], section: section, repository: repository, collection: .album(10))
        let refreshes = await repository.timelineRefreshes(collection: .album(10))
        await repository.setPendingRemovals([.album(10): [try CaptureDay(year: 2024, month: 1, day: 1): [2]]])
        let withRemoved = await repository.cachedContainment(of: selection([1, 2]), in: [.album(10)])
        XCTAssertTrue(withRemoved.isEmpty)
        let others = await repository.cachedContainment(of: selection([1]), in: [.album(10)])
        XCTAssertEqual(others, [.album(10)])
        // The browser reads the removed items without waiting for the repository.
        XCTAssertEqual(repository.pendingRemovalIDs(in: .album(10)), [2])
        await repository.settlePendingRemovals()
        XCTAssertEqual(repository.pendingRemovalIDs(in: .album(10)), [])
        _ = refreshes
    }
}

private struct ContainmentNoNetworkTransport: TestPhotosTransport {}

/// One Personal Library day and owned album 10, which an add extends.
private actor ContainmentAlbumTransport: TestPhotosTransport {
    let photos: [PhotoItem]
    var members: [Int64]
    var written: [Int64] = []
    var pageReads = 0
    var failAdd = false
    /// The NAS accepts the add but keeps the album unchanged.
    var ignoreAdd = false
    var scansAfterAdd = 0
    /// Holds the album scan that follows an add while blocked.
    let readBack = TestReleaseGate<Bool>(released: [true])
    init(photos: [PhotoItem], members: [Int64]) { self.photos = photos; self.members = members }
    func configure(failAdd: Bool = false, ignoreAdd: Bool = false) { self.failAdd = failAdd; self.ignoreAdd = ignoreAdd }

    private var day: CaptureDay { try! CaptureDay(time: photos[0].time) }
    private var summary: AlbumSummary { AlbumSummary(id: 10, name: "Pinned", itemCount: members.count) }
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { throw SynologyAPIError.api(103) }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [CollectionDayCount(day: day, count: photos.count)], completeness: initial ? .partial : .complete)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        pageReads += 1
        let items = request.collection.albumID == 10 ? photos.filter { members.contains($0.id) } : photos
        return try fixtureBatch(items, request: request, fields: fields)
    }
    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] {
        if !written.isEmpty {
            scansAfterAdd += 1
            try await readBack.wait(for: true)
        }
        return Array(photos.filter { members.contains($0.id) }.map { DayTimelineEntry(id: $0.id, time: $0.time) }.dropFirst(offset).prefix(limit))
    }
    func albums() async throws -> [AlbumSummary] { [summary] }
    func album(id: Int64) async throws -> AlbumSummary { summary }
    func addItems(_ itemIDs: [Int64], toAlbum id: Int64) async throws {
        written = itemIDs
        if failAdd { throw TestFailure("Add failed") }
        if !ignoreAdd { members += itemIDs.filter { !members.contains($0) } }
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { space == .personal ? photos.filter { ids.contains($0.id) } : [] }
    func albumItems(ids: [Int64], albumID: Int64) async throws -> [PhotoItem] { photos.filter { ids.contains($0.id) && members.contains($0.id) } }
}
