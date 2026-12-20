import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

fileprivate actor ViewerTransport: TestPhotosTransport {
    var pages: [Int: [PhotoItem]] = [:]
    var blockedPages: Set<Int> = []
    private let releasedPages = TestReleaseGate<Int>()
    /// Reads left to drop per page, as the request queue drops a preload.
    var droppedPageReads: [Int: Int] = [:]
    var blockedFullImages: Set<Int64> = []
    private let releasedFullImages = TestReleaseGate<Int64>()
    var blockedThumbnails: Set<Int64> = []
    private let releasedThumbnails = TestReleaseGate<Int64>()
    var failedFullImages: Set<Int64> = []
    /// Originals the NAS withholds with API error 117, as for a view-only folder.
    var refusedFullImages: Set<Int64> = []
    var failImages = false
    private(set) var pageCalls: [Int] = []
    private(set) var pageCollections: [PhotoCollectionDescriptor] = []
    private(set) var thumbnailCalls: [Int64] = []
    private(set) var thumbnailRequests: [(Int64, ThumbnailSize)] = []
    private(set) var cancelledThumbnails: Set<Int64> = []
    private(set) var fullImageCalls: [Int64] = []
    private(set) var fullImageKeys: [String] = []
    private(set) var cancelledFullImages: Set<Int64> = []
    private(set) var favoriteRequests: [(Int64, Bool)] = []
    private(set) var favoriteWrites: [(Int64, Bool)] = []
    var failFavorite = false
    var blockFavorite = false
    private let releasedFavorite = TestReleaseGate<Bool>()

    func configure(pages: [Int: [PhotoItem]], blockedPages: Set<Int> = [],
                   blockedFullImages: Set<Int64> = [], blockedThumbnails: Set<Int64> = [],
                   failedFullImages: Set<Int64> = [], refusedFullImages: Set<Int64> = [], failImages: Bool = false) {
        self.pages = pages
        self.blockedPages = blockedPages
        self.blockedFullImages = blockedFullImages
        self.blockedThumbnails = blockedThumbnails
        self.failedFullImages = failedFullImages
        self.refusedFullImages = refusedFullImages
        self.failImages = failImages
    }

    func dropPageReads(_ offset: Int, count: Int) { droppedPageReads[offset] = count }
    func releasePage(_ offset: Int) async { await releasedPages.release(offset) }
    func releaseFullImage(_ id: Int64) async { await releasedFullImages.release(id) }
    func releaseThumbnail(_ id: Int64) async { await releasedThumbnails.release(id) }
    func setFavoriteFailure(_ enabled: Bool) { failFavorite = enabled }
    func setFavoriteBlocked(_ enabled: Bool) { blockFavorite = enabled }
    func releaseFavoriteWrite() async { await releasedFavorite.release(true) }

    func setFavorite(itemIDs: [Int64], favorite: Bool, space: PhotoSpace) async throws {
        favoriteRequests.append(contentsOf: itemIDs.map { ($0, favorite) })
        if blockFavorite { try await releasedFavorite.wait(for: true) }
        if failFavorite { throw TestFailure("Favorite write failed") }
        favoriteWrites.append(contentsOf: itemIDs.map { ($0, favorite) })
    }
    private func loadItems(in section: TimelineSection) async throws -> [PhotoItem] {
        pageCalls.append(section.offset)
        if blockedPages.contains(section.offset) { try await releasedPages.wait(for: section.offset) }
        if let left = droppedPageReads[section.offset], left > 0 {
            droppedPageReads[section.offset] = left - 1
            throw CancellationError()
        }
        return pages[section.offset] ?? []
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        let days = try pages.keys.sorted().map { key in
            try CollectionDayCount(day: CaptureDay(year: 2024, month: 4, day: key == 0 ? 3 : 2), count: pages[key]!.count)
        }
        return try CollectionDayCatalog(days: days, completeness: initial ? .partial : .complete)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        pageCollections.append(request.collection)
        var rows: [PhotoItem] = []
        if request.newestDay.day == 3 && request.oldestDay.day <= 3 {
            let key = request.offset == 0 ? 0 : request.offset
            let section = TimelineSection(offset: key, limit: request.limit, list: [])
            rows += try await loadItems(in: section).map { try fixtureItem($0, on: CaptureDay(year: 2024, month: 4, day: 3)) }
        }
        if request.oldestDay.day <= 2 && request.newestDay.day >= 2 {
            let key = pages[2] != nil ? 2 : 1
            rows += try await loadItems(in: TimelineSection(offset: key, limit: request.limit, list: [])).map { try fixtureItem($0, on: CaptureDay(year: 2024, month: 4, day: 2)) }
        }
        return CollectionBatchResult(items: rows, profile: fields)
    }
    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize,
                   space: PhotoSpace) async throws -> Data {
        thumbnailCalls.append(descriptor.unitID)
        thumbnailRequests.append((descriptor.unitID, size))
        if failImages { throw TestFailure("Offline") }
        do {
            if blockedThumbnails.contains(descriptor.unitID) {
                try await releasedThumbnails.wait(for: descriptor.unitID)
            }
        } catch is CancellationError {
            cancelledThumbnails.insert(descriptor.unitID)
            throw CancellationError()
        }
        return Data([UInt8(truncatingIfNeeded: descriptor.unitID), 0x54])
    }
    func fullImage(_ resource: FullImageResource,
                   etag: String?, lastModified: String?) async throws -> MediaResponse {
        fullImageCalls.append(resource.unitID)
        fullImageKeys.append(resource.cacheKey)
        if failImages { throw TestFailure("Offline") }
        if failedFullImages.contains(resource.unitID) {
            throw TestFailure("Original failed")
        }
        if refusedFullImages.contains(resource.unitID) { throw SynologyAPIError.api(117) }
        do {
            if blockedFullImages.contains(resource.unitID) {
                try await releasedFullImages.wait(for: resource.unitID)
            }
        } catch is CancellationError {
            cancelledFullImages.insert(resource.unitID)
            throw CancellationError()
        }
        return MediaResponse(data: Data([UInt8(truncatingIfNeeded: resource.unitID), 0x46]),
                                 etag: "full-\(resource.unitID)", lastModified: nil)
    }
}

/// One day of items, served at any offset as the NAS does.
fileprivate actor DayTransport: TestPhotosTransport {
    private let items: [PhotoItem]
    init(items: [PhotoItem]) { self.items = items }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [CollectionDayCount(day: CaptureDay(year: 2024, month: 4, day: 3), count: items.count)],
                                 completeness: initial ? .partial : .complete)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        CollectionBatchResult(items: Array(items.dropFirst(request.offset).prefix(request.limit)), profile: fields)
    }
    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, space: PhotoSpace) async throws -> Data {
        throw TestFailure("No images")
    }
}

class PhotoViewerSessionTestCase: XCTestCase {
    fileprivate let server = URL(string: "https://viewer.example.invalid")!
    fileprivate let credentials = SynologyCredentials(username: "viewer", password: "unused")

    fileprivate func root() -> URL { temporaryTestRoot("SynoViewerTest") }

    fileprivate func item(_ id: Int, type: String = "photo", revision: String? = nil, folder: Int? = nil,
                          fileExtension: String = "jpg") throws -> PhotoItem {
        let key = revision ?? "key-\(id)"
        let folderField = folder.map { "\"folder_id\":\($0)," } ?? ""
        let json = """
        {"id":\(id),"filename":"\(id).\(fileExtension)","time":1711929600,"type":"\(type)",\(folderField)"additional":{"thumbnail":{"unit_id":\(id),"cache_key":"\(key)","sm":"ready","m":"ready","xl":"ready"}}}
        """
        return try JSONDecoder().decode(PhotoItem.self, from: Data(json.utf8))
    }

    fileprivate func snapshot() -> TimelineSnapshot {
        return TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 2, list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)]),
            TimelineSection(offset: 0, limit: 2, list: [TimelineDay(year: 2024, month: 4, day: 2, itemCount: 2)])
        ])
    }

    fileprivate func repository(root: URL, transport: any PhotosTransport) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: credentials, baseURL: server,
                                   cacheRoot: root, transport: transport)
    }

}

final class PhotoViewerNavigationTests: PhotoViewerSessionTestCase {
    func testNavigationUsesExactSectionOffsetsAndClampsAtBounds() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        await session.navigatePrevious()
        var state = await session.state()
        XCTAssertEqual(state.desiredLocation,
                       PhotoViewerLocation(sectionIndex: 0, pageOffset: 0, ordinal: 0))
        await session.navigate(by: 3)
        state = await session.state()
        XCTAssertEqual(state.desiredLocation,
                       PhotoViewerLocation(sectionIndex: 1, pageOffset: 1, ordinal: 3))
        let resolved = await waitUntil { await session.state().item?.id == 4 }
        XCTAssertTrue(resolved)
        await session.navigateNext()
        state = await session.state()
        let pageCount = await session.retainedPageCount()
        XCTAssertEqual(state.desiredLocation.ordinal, 3)
        XCTAssertLessThanOrEqual(pageCount, 3)
        await session.close()
    }

    func testFilmstripIsBoundedAndCanNavigateAcrossPages() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: Array(items[0...1]),
                                                               pageVerified: true), allowNetwork: true)
        await session.setFilmstripEnabled(true)
        let initial = await session.state()
        XCTAssertEqual(initial.filmstrip.map(\.ordinal), [0, 1, 2, 3])
        XCTAssertEqual(initial.filmstrip[1].item?.id, items[1].id)
        await session.applyFavorites([items[1].id: true])
        let updated = await session.state()
        XCTAssertEqual(updated.filmstrip[1].item?.isFavorite, true)
        await session.navigate(by: 3)
        let selected = await session.state()
        XCTAssertEqual(selected.desiredLocation.ordinal, 3)
        let pageCount = await session.retainedPageCount()
        XCTAssertLessThanOrEqual(pageCount, 3)
        await session.setFilmstripEnabled(false)
        let hidden = await session.state()
        XCTAssertTrue(hidden.filmstrip.isEmpty)
        await session.close()
    }

    func testRapidNavigationKeepsLatestDesiredItemAndCancelsObsoleteImage() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])],
                                  blockedPages: [2], blockedFullImages: [2, 4])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        await session.navigateNext()
        let secondStarted = await waitUntil { await transport.fullImageCalls.contains(2) }
        XCTAssertTrue(secondStarted)
        await session.navigateNext()
        await session.navigateNext()
        var state = await session.state()
        XCTAssertEqual(state.desiredLocation,
                       PhotoViewerLocation(sectionIndex: 1, pageOffset: 1, ordinal: 3))
        await transport.releasePage(2)
        let fourthResolved = await waitUntil { await session.state().item?.id == 4 }
        XCTAssertTrue(fourthResolved)
        let obsoleteCancelled = await waitUntil { await transport.cancelledFullImages.contains(2) }
        XCTAssertTrue(obsoleteCancelled)
        state = await session.state()
        XCTAssertNotEqual(state.item?.id, 3)
        await session.close()
    }

    func testNeighborPageReadSurvivesRetry() async throws {
        try await checkNeighborPageRead { session, _ in await session.retry() }
    }

    func testNeighborPageReadSurvivesReconnect() async throws {
        try await checkNeighborPageRead(failedOriginals: [2]) { session, repository in
            let observing = await waitUntil { await !repository.authenticationState.connectionObservers.isEmpty }
            XCTAssertTrue(observing)
            let failed = await waitUntil {
                if case .failure = await session.state().fullImageStatus { return true }
                return false
            }
            XCTAssertTrue(failed)
            await repository.reachabilityChanged(false)
            await repository.reachabilityChanged(true)
        }
    }

    /// A viewer on photo 2 that is still reading the page of photos 3 and 4.
    private func sessionReadingNextPage(root cacheRoot: URL) async throws -> (PhotoViewerSession, ViewerTransport) {
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])], blockedPages: [2])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal), index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let reading = await waitUntil { await transport.pageCalls.contains(2) }
        XCTAssertTrue(reading)
        return (session, transport)
    }

    func testDroppedPreloadIsReadAgainForThePhotoWaitingOnIt() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let (session, transport) = try await sessionReadingNextPage(root: cacheRoot)
        await transport.dropPageReads(2, count: 1)
        await session.navigateNext()
        await transport.releasePage(2)
        let shown = await waitUntil { await session.state().item?.id == 3 }
        XCTAssertTrue(shown)
        await session.close()
    }

    func testDroppedPreloadIsReadAgainOnlyOnce() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let (session, transport) = try await sessionReadingNextPage(root: cacheRoot)
        await transport.dropPageReads(2, count: .max)
        await session.navigateNext()
        await transport.releasePage(2)
        let ended = await waitUntil {
            let calls = await transport.pageCalls.filter { $0 == 2 }.count
            let reading = await session.metadata.pageJobs[1] != nil
            return calls >= 2 && !reading
        }
        XCTAssertTrue(ended)
        let calls = await transport.pageCalls
        XCTAssertEqual(calls.filter { $0 == 2 }.count, 2)
        await session.close()
    }

    /// The failure arrives before the navigation and the end of the read after it.
    func testPreloadThatFailedJustBeforeNavigationIsReadAgain() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let (session, transport) = try await sessionReadingNextPage(root: cacheRoot)
        let current = await session.metadata.pageJobs[1]?.id
        let preload = try XCTUnwrap(current)
        await session.receivePage(.failure(.unexpected("Preload failed")), sectionIndex: 1, id: preload)
        await session.navigateNext()
        await session.finishPage(sectionIndex: 1, id: preload)
        let replacement = await session.metadata.pageJobs[1]?.id
        XCTAssertNotNil(replacement)
        XCTAssertNotEqual(replacement, preload)
        await transport.releasePage(2)
        let shown = await waitUntil { await session.state().item?.id == 3 }
        XCTAssertTrue(shown)
        await session.close()
    }

    /// `interrupt` restarts the current photo while the next photo's page is still being read.
    private func checkNeighborPageRead(
        failedOriginals: Set<Int64> = [],
        interrupt: (PhotoViewerSession, CachedPhotosRepository) async -> Void
    ) async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let pages = [0: Array(items[0...1]), 2: Array(items[2...3])]
        let transport = ViewerTransport()
        await transport.configure(pages: pages, blockedPages: [2], failedFullImages: failedOriginals)
        let repository = try repository(root: cacheRoot, transport: transport)
        // With the current page cached, only the next one is read.
        for await _ in await repository.page(snapshot().sections[0], collection: .library(.personal)) {}
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: pages[0],
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let neighborStarted = await waitUntil { await transport.pageCalls.contains(2) }
        XCTAssertTrue(neighborStarted)

        await interrupt(session, repository)
        await transport.configure(pages: pages, blockedPages: [2])
        let recovered = await waitUntil { await session.state().fullImageData == Data([2, 0x46]) }
        XCTAssertTrue(recovered)

        await session.navigateNext()
        await transport.releasePage(2)
        let shown = await waitUntil {
            let state = await session.state()
            return state.item?.id == 3 && state.metadataVerified
        }
        XCTAssertTrue(shown, "The next photo must appear when its page arrives")
        let calls = await transport.pageCalls
        XCTAssertEqual(calls.filter { $0 == 2 }.count, 1, "The read already in progress is used")
        await session.close()
    }
}

final class PhotoViewerAssetLifecycleTests: PhotoViewerSessionTestCase {
    func testPrefetchStartsOnlyAfterCurrentFullImageAndStaysAdjacent() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])],
                                  blockedFullImages: [2, 1, 3])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let currentStarted = await waitUntil { await transport.fullImageCalls == [2] }
        XCTAssertTrue(currentStarted)
        try? await Task.sleep(for: .milliseconds(25))
        var calls = await transport.fullImageCalls
        XCTAssertEqual(calls, [2])

        await transport.releaseFullImage(2)
        let prefetchCreated = await waitUntil { await session.speculativeFullImageCount() == 2 }
        XCTAssertTrue(prefetchCreated)
        let speculativeCount = await session.speculativeFullImageCount()
        XCTAssertLessThanOrEqual(speculativeCount, 2)
        let oneNeighborStarted = await waitUntil {
            let calls = await transport.fullImageCalls
            return calls.contains(1) || calls.contains(3)
        }
        XCTAssertTrue(oneNeighborStarted)
        calls = await transport.fullImageCalls
        XCTAssertFalse(calls.contains(4))
        await session.navigatePrevious()
        let promoted = await waitUntil { await session.state().item?.id == 1 }
        XCTAssertTrue(promoted)
        let selectedStarted = await waitUntil { await transport.fullImageCalls.contains(1) }
        XCTAssertTrue(selectedStarted)
        try? await Task.sleep(for: .milliseconds(20))
        calls = await transport.fullImageCalls
        XCTAssertEqual(calls.filter { $0 == 1 }.count, 1,
                       "An in-flight neighboring transfer should be promoted rather than restarted")
        XCTAssertFalse(calls.contains(4))
        await transport.releaseFullImage(1)
        let promotedData = await waitUntil { await session.state().fullImageData == Data([1, 0x46]) }
        XCTAssertTrue(promotedData)
        await session.close()
    }

    func testThumbnailBufferWarmsBothNeighborsBeforeCurrentOriginalSucceeds() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])],
                                  blockedFullImages: [2])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let buffered = await waitUntil {
            let calls = await transport.thumbnailCalls
            return calls.contains(1) && calls.contains(3)
        }
        XCTAssertTrue(buffered)
        let fullCalls = await transport.fullImageCalls
        XCTAssertFalse(fullCalls.contains(1))
        XCTAssertFalse(fullCalls.contains(3))
        await session.close()
    }

    func testLargeViewerPreviewAndOriginalWaitForStableSelection() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])],
                                  blockedFullImages: [2])
        let repository = try repository(root: cacheRoot, transport: transport)
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         thumbnailSize: .sm, imageQuality: .largeThenOriginal,
                                         allowNetwork: true)
        _ = await session.state()
        try await Task.sleep(for: .milliseconds(40))
        let earlyThumbnails = await transport.thumbnailRequests
        let earlyOriginals = await transport.fullImageCalls
        XCTAssertTrue(earlyThumbnails.contains { $0.0 == 2 && $0.1 == .sm })
        XCTAssertFalse(earlyThumbnails.contains { $0.1 == .xl })
        XCTAssertTrue(earlyOriginals.isEmpty)
        let earlyState = await session.state()
        XCTAssertTrue(earlyState.isLoadingLargePreview)

        let concurrent = await waitUntil {
            let thumbnails = await transport.thumbnailRequests
            let originals = await transport.fullImageCalls
            return [1, 2, 3].allSatisfy { id in
                thumbnails.contains { $0.0 == Int64(id) && $0.1 == .sm } &&
                    thumbnails.contains { $0.0 == Int64(id) && $0.1 == .xl }
            } && originals.contains(2)
        }
        XCTAssertTrue(concurrent)
        let neighborPreviewsReady = await waitUntil {
            let state = await session.state()
            return state.previousNeighbor?.largePreviewData == Data([1, 0x54]) &&
                state.nextNeighbor?.largePreviewData == Data([3, 0x54])
        }
        XCTAssertTrue(neighborPreviewsReady)
        let state = await session.state()
        XCTAssertEqual(state.thumbnailData, Data([2, 0x54]))
        XCTAssertNil(state.fullImageData)

        let descriptor = try XCTUnwrap(items[1].additional?.thumbnail)
        let namespace = CacheKey.namespace(server: server, account: credentials.username)
        let entry = try await repository.store.get(
            CacheKey.thumbnail(scope: .space(.personal), namespace: namespace, descriptor: descriptor, size: .xl, collection: .library(.personal))
        )
        XCTAssertEqual(entry?.kind, .previewThumbnail)
        await session.close()
    }

    func testViewerUsesCachedSmallerRenditionWhileConfiguredXLDownloads() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(12)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected]], blockedThumbnails: [12])
        let repository = try repository(root: cacheRoot, transport: transport)
        try await repository.setConfiguredThumbnailSize(.xl)
        let descriptor = try XCTUnwrap(selected.additional?.thumbnail)
        let namespace = CacheKey.namespace(server: server, account: credentials.username)
        let medium = CacheKey.thumbnailIdentity(scope: .space(.personal), namespace: namespace, descriptor: descriptor, size: .m, collection: .library(.personal))
        try await repository.store.put(medium.key, kind: .thumbnail, data: Data([0xAA]),
                                       validatedRun: "older-run", thumbnail: medium)
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
            index: LibraryIndex(snapshot: oneSection),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: selected,
                                  page: [selected], pageVerified: true),
            thumbnailSize: .xl, allowNetwork: true)

        let fallbackLoaded = await waitUntil { await session.state().thumbnailData == Data([0xAA]) }
        XCTAssertTrue(fallbackLoaded)
        let exactStarted = await waitUntil {
            await transport.thumbnailRequests.contains { $0.0 == 12 && $0.1 == .xl }
        }
        XCTAssertTrue(exactStarted)
        await transport.releaseThumbnail(12)
        let exactLoaded = await waitUntil { await session.state().thumbnailData == Data([12, 0x54]) }
        XCTAssertTrue(exactLoaded)
        await session.close()
    }

    func testRapidNavigationOnlyStartsExpensiveRequestsForSettledSelection() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         thumbnailSize: .sm, imageQuality: .largeThenOriginal,
                                         allowNetwork: true)
        _ = await session.state()
        await session.navigateNext()
        await session.navigateNext()
        await session.navigateNext()
        let resolved = await waitUntil { await session.state().item?.id == 4 }
        XCTAssertTrue(resolved)

        try await Task.sleep(for: .milliseconds(40))
        let earlyThumbnails = await transport.thumbnailRequests
        let earlyOriginals = await transport.fullImageCalls
        XCTAssertFalse(earlyThumbnails.contains { $0.0 < 4 && $0.1 == .xl })
        XCTAssertFalse(earlyOriginals.contains { $0 < 4 })

        let settled = await waitUntil {
            let thumbnails = await transport.thumbnailRequests
            let originals = await transport.fullImageCalls
            return thumbnails.contains { $0.0 == 4 && $0.1 == .xl } && originals.contains(4)
        }
        XCTAssertTrue(settled)
        await session.close()
    }

    func testLargeThenOriginalIsInactiveForXLAndOriginalPreservesConfiguredSize() async throws {
        let xlRoot = root(); defer { try? FileManager.default.removeItem(at: xlRoot) }
        let selected = try item(8)
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let xlTransport = ViewerTransport()
        await xlTransport.configure(pages: [0: [selected]])
        let xlRepository = try repository(root: xlRoot, transport: xlTransport)
        let xlSession = PhotoViewerSession(repository: xlRepository, collection: .library(.personal),
            index: LibraryIndex(snapshot: oneSection),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: selected,
                                  page: [selected], pageVerified: true),
            thumbnailSize: .xl, imageQuality: .largeThenOriginal, allowNetwork: true)
        _ = await xlSession.state()
        let xlLoaded = await waitUntil { await xlSession.state().thumbnailData != nil }
        XCTAssertTrue(xlLoaded)
        let xlDescriptor = try XCTUnwrap(selected.additional?.thumbnail)
        let namespace = CacheKey.namespace(server: server, account: credentials.username)
        let xlEntry = try await xlRepository.store.get(
            CacheKey.thumbnail(scope: .space(.personal), namespace: namespace, descriptor: xlDescriptor, size: .xl, collection: .library(.personal))
        )
        XCTAssertEqual(xlEntry?.kind, .thumbnail)
        await xlSession.close()

        let offRoot = root(); defer { try? FileManager.default.removeItem(at: offRoot) }
        let offTransport = ViewerTransport()
        await offTransport.configure(pages: [0: [selected]])
        let offSession = PhotoViewerSession(repository: try repository(root: offRoot, transport: offTransport), collection: .library(.personal),
            index: LibraryIndex(snapshot: oneSection),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: selected,
                                  page: [selected], pageVerified: true),
            thumbnailSize: .sm, imageQuality: .original, allowNetwork: true)
        _ = await offSession.state()
        let offLoaded = await waitUntil { await offSession.state().thumbnailData != nil }
        XCTAssertTrue(offLoaded)
        let requests = await offTransport.thumbnailRequests
        XCTAssertTrue(requests.contains { $0.0 == 8 && $0.1 == .sm })
        XCTAssertFalse(requests.contains { $0.1 == .xl })
        await offSession.close()
    }

    func testWithheldOriginalShowsLargePreviewAndIsNotRequestedAgainInItsFolder() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(7, folder: 950), second = try item(8, folder: 950)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first, second]], refusedFullImages: [7, 8])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 2,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.shared),
            index: LibraryIndex(snapshot: snapshot),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: first, page: [first, second], pageVerified: true),
            thumbnailSize: .m, imageQuality: .original, allowNetwork: true)
        _ = await session.state()
        let limited = await waitUntil {
            let state = await session.state()
            return state.fullImageLimit == .refused && state.thumbnailIsLargePreview
        }
        XCTAssertTrue(limited)
        let firstState = await session.state()
        if case .failure = firstState.fullImageStatus { XCTFail("A withheld original must not be reported as a failure") }
        let thumbnailRequests = await transport.thumbnailRequests
        XCTAssertTrue(thumbnailRequests.contains { $0.0 == 7 && $0.1 == .xl })
        await session.navigateNext()
        let next = await waitUntil {
            let state = await session.state()
            return state.item?.id == 8 && state.fullImageLimit == .refused && state.thumbnailIsLargePreview
        }
        XCTAssertTrue(next)
        let fullImageCalls = await transport.fullImageCalls
        XCTAssertFalse(fullImageCalls.contains(8))
        XCTAssertEqual(fullImageCalls.filter { $0 == 7 }.count, 1)
        await session.close()
    }

    func testLargeQualityShowsLargePreviewsAndNeverLoadsOriginals() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 3,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 3)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
            index: LibraryIndex(snapshot: snapshot),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1, item: items[1], page: items, pageVerified: true),
            thumbnailSize: .sm, imageQuality: .large, allowNetwork: true)
        _ = await session.state()
        let shown = await waitUntil {
            let state = await session.state()
            return state.thumbnailIsLargePreview && state.thumbnailData == Data([2, 0x54]) &&
                state.previousNeighbor?.largePreviewData == Data([1, 0x54]) &&
                state.nextNeighbor?.largePreviewData == Data([3, 0x54])
        }
        XCTAssertTrue(shown)
        let state = await session.state()
        XCTAssertEqual(state.fullImageLimit, .qualitySetting)
        XCTAssertFalse(state.isLoadingLargePreview)
        if case .failure = state.fullImageStatus { XCTFail("Skipping originals by setting is not a failure") }

        await session.navigateNext()
        let next = await waitUntil {
            let state = await session.state()
            return state.item?.id == 3 && state.fullImageLimit == .qualitySetting && state.thumbnailIsLargePreview
        }
        XCTAssertTrue(next)
        try await Task.sleep(for: .milliseconds(200))
        let fullImageCalls = await transport.fullImageCalls
        XCTAssertTrue(fullImageCalls.isEmpty)
        let speculativeOriginals = await session.speculativeFullImageCount()
        XCTAssertEqual(speculativeOriginals, 0)
        await session.close()
    }

    func testRAWQualityAppliesOnlyToRAWFiles() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2, fileExtension: "RAF"), item(3)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 3,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 3)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
            index: LibraryIndex(snapshot: snapshot),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1, item: items[1], page: items, pageVerified: true),
            thumbnailSize: .sm, imageQuality: .original, rawImageQuality: .large, allowNetwork: true)
        _ = await session.state()
        let raw = await waitUntil {
            let state = await session.state()
            return state.fullImageLimit == .qualitySetting && state.thumbnailIsLargePreview
        }
        XCTAssertTrue(raw)

        await session.navigateNext()
        let photo = await waitUntil {
            let state = await session.state()
            return state.item?.id == 3 && state.fullImageLimit == nil && state.fullImageData != nil
        }
        XCTAssertTrue(photo)
        let fullImageCalls = await transport.fullImageCalls
        XCTAssertTrue(fullImageCalls.contains(3))
        XCTAssertFalse(fullImageCalls.contains(2))
        let speculativeOriginals = await session.speculativeFullImageCount()
        XCTAssertEqual(speculativeOriginals, 0, "The RAW neighbor's original is not prefetched")
        await session.close()
    }

    func testFullImageFailureRetainsLargePreview() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(9)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected]], failedFullImages: [9])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
            index: LibraryIndex(snapshot: snapshot),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: selected,
                                  page: [selected], pageVerified: true),
            thumbnailSize: .sm, imageQuality: .largeThenOriginal, allowNetwork: true)
        _ = await session.state()
        let retained = await waitUntil {
            let state = await session.state()
            if case .failure("Original failed") = state.fullImageStatus {
                return state.thumbnailData == Data([9, 0x54]) && state.fullImageData == nil
            }
            return false
        }
        XCTAssertTrue(retained)
        await session.close()
    }

    func testSelectingInflightAdjacentPreviewPromotesItAndCancelsObsoleteNeighbor() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items], blockedFullImages: [2],
                                  blockedThumbnails: [1, 3])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 3,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 3)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
            index: LibraryIndex(snapshot: snapshot),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1, item: items[1],
                                  page: items, pageVerified: true),
            thumbnailSize: .sm, imageQuality: .largeThenOriginal, allowNetwork: true)
        _ = await session.state()
        let neighborsStarted = await waitUntil {
            let requests = await transport.thumbnailRequests
            return [1, 3].allSatisfy { id in
                requests.contains { $0.0 == Int64(id) && $0.1 == .sm } &&
                    requests.contains { $0.0 == Int64(id) && $0.1 == .xl }
            }
        }
        XCTAssertTrue(neighborsStarted)
        let speculativeCount = await session.speculativeThumbnailCount()
        XCTAssertLessThanOrEqual(speculativeCount, 4)

        await session.navigatePrevious()
        await transport.releaseThumbnail(1)
        let selectedLoaded = await waitUntil {
            let state = await session.state()
            return state.item?.id == 1 && state.thumbnailData == Data([1, 0x54])
        }
        XCTAssertTrue(selectedLoaded)
        let requests = await transport.thumbnailRequests
        XCTAssertEqual(requests.filter { $0.0 == 1 && $0.1 == .sm }.count, 1,
                       "Selecting a prefetched configured thumbnail must reuse its shared transfer")
        XCTAssertEqual(requests.filter { $0.0 == 1 && $0.1 == .xl }.count, 1,
                       "Selecting a prefetched large preview must reuse its shared transfer")
        let obsoleteCancelled = await waitUntil { await transport.cancelledThumbnails.contains(3) }
        XCTAssertTrue(obsoleteCancelled)
        await session.close()
    }

    func testNavigationKeepsUnloadedNeighborPageForThumbnailBuffer() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])],
                                  blockedPages: [2], blockedFullImages: [2])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot()),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        await session.navigateNext()
        let neighborPageStarted = await waitUntil { await transport.pageCalls.contains(2) }
        XCTAssertTrue(neighborPageStarted)

        await transport.releasePage(2)
        let nextThumbnailBuffered = await waitUntil { await transport.thumbnailCalls.contains(3) }
        XCTAssertTrue(nextThumbnailBuffered,
                      "Navigation must not cancel metadata needed to buffer the next thumbnail")
        let fullCalls = await transport.fullImageCalls
        XCTAssertFalse(fullCalls.contains(3),
                       "Original prefetch must remain gated on the current original succeeding")
        await session.close()
    }

    func testAdjacentConfiguredThumbnailsAreRetainedForInstantNavigation() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3, type: "live")]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 3,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 3)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: items,
                                                               pageVerified: true),
                                         thumbnailSize: .m, allowNetwork: true)
        _ = await session.state()
        let neighborsReady = await waitUntil {
            let state = await session.state()
            return state.previousNeighbor?.itemID == 1 &&
                state.previousNeighbor?.isLivePhoto == false &&
                state.previousNeighbor?.thumbnailIdentity == "1:key-1" &&
                state.previousNeighbor?.thumbnailData == Data([1, 0x54]) &&
                state.nextNeighbor?.itemID == 3 &&
                state.nextNeighbor?.isLivePhoto == true &&
                state.nextNeighbor?.thumbnailIdentity == "3:key-3" &&
                state.nextNeighbor?.thumbnailData == Data([3, 0x54])
        }
        XCTAssertTrue(neighborsReady)
        await session.close()
    }

    func testThumbnailLookaheadWarmsTwoItemsInEachDirection() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try (1...5).map { try item($0) }
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items], blockedFullImages: [3])
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 5,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 5)])])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
            index: LibraryIndex(snapshot: snapshot),
            seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 2, item: items[2],
                                  page: items, pageVerified: true),
            thumbnailSize: .m, allowNetwork: true)
        _ = await session.state()
        let ready = await waitUntil {
            let state = await session.state()
            return Set(state.thumbnailLookahead.compactMap { $0.thumbnailData == nil ? nil : $0.itemID }) == [1, 5]
        }
        XCTAssertTrue(ready)
        let fullCalls = await transport.fullImageCalls
        XCTAssertFalse(fullCalls.contains(1))
        XCTAssertFalse(fullCalls.contains(5))
        await session.close()
    }

    func testCachedXLNeighborsAreRetainedWithoutNetwork() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items])
        let repository = try repository(root: cacheRoot, transport: transport)
        for neighbor in [items[1], items[2]] {
            let descriptor = try XCTUnwrap(neighbor.additional?.thumbnail)
            for await _ in await repository.thumbnail(descriptor, size: .xl, allowNetwork: true, collection: .library(.personal)) {}
        }
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 3,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 3)])])
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: items,
                                                               pageVerified: true),
                                         thumbnailSize: .xl, allowNetwork: false)
        _ = await session.state()
        let neighborReady = await waitUntil {
            let state = await session.state()
            return state.nextNeighbor?.itemID == 2 &&
                state.nextNeighbor?.thumbnailIdentity == "2:key-2" &&
                state.nextNeighbor?.thumbnailData == Data([2, 0x54])
        }
        XCTAssertTrue(neighborReady)
        await session.close()
    }

    func testCachedFallbackThumbnailIsRetainedForInstantNavigation() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2)]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items])
        let repository = try repository(root: cacheRoot, transport: transport)
        let descriptor = try XCTUnwrap(items[1].additional?.thumbnail)
        for await _ in await repository.thumbnail(descriptor, size: .xl, allowNetwork: true, collection: .library(.personal)) {}
        let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 2,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)])])
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: items,
                                                               pageVerified: true),
                                         thumbnailSize: .m, allowNetwork: false)
        _ = await session.state()
        let neighborReady = await waitUntil {
            let state = await session.state()
            return state.nextNeighbor?.itemID == 2 &&
                state.nextNeighbor?.thumbnailIdentity == "2:key-2" &&
                state.nextNeighbor?.thumbnailData == Data([2, 0x54])
        }
        XCTAssertTrue(neighborReady)
        await session.close()
    }

    /// Originals are still revalidated; an exact cached thumbnail is current for its cache_key
    /// and makes no network request, so going offline does not mark it as failed.
    func testCachedImagesRemainVisibleWhenOriginalValidationFails() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(7)
        let warmingTransport = ViewerTransport()
        await warmingTransport.configure(pages: [0: [selected]])
        let warmingRepository = try repository(root: cacheRoot, transport: warmingTransport)
        for await _ in await warmingRepository.thumbnail(try XCTUnwrap(selected.additional?.thumbnail),
                                                          size: .xl, allowNetwork: true, collection: .library(.personal)) {}
        for await _ in await warmingRepository.fullImage(try XCTUnwrap(selected.fullImageResource(in: .space(.personal)))) {}

        let offlineTransport = ViewerTransport()
        await offlineTransport.configure(pages: [0: [selected]], failImages: true)
        let offlineRepository = try repository(root: cacheRoot, transport: offlineTransport)
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: offlineRepository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: oneSection),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected],
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let failedAfterCache = await waitUntil {
            let state = await session.state()
            guard state.thumbnailData != nil, state.fullImageData != nil else { return false }
            if case .ready(verified: false, validationFailure: .some("Offline")) = state.fullImageStatus,
               case .ready(verified: true, validationFailure: nil) = state.thumbnailStatus {
                return true
            }
            return false
        }
        XCTAssertTrue(failedAfterCache)
        let offlineThumbnailRequests = await offlineTransport.thumbnailCalls
        XCTAssertEqual(offlineThumbnailRequests, [])
        await session.close()
    }
}

final class PhotoViewerMetadataValidationTests: PhotoViewerSessionTestCase {
    func testVerifiedMetadataRevisionReplacesProvisionalResourceBeforeNetworkImage() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let old = try item(1, revision: "old")
        let replacement = try item(1, revision: "new")
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [replacement]])
        let repository = try repository(root: cacheRoot, transport: transport)
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: oneSection),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: old, page: [old], pageVerified: false),
                                         allowNetwork: true)
        _ = await session.state()
        let replaced = await waitUntil {
            let state = await session.state()
            return state.item?.additional?.thumbnail?.cacheKey == "new" && state.metadataVerified &&
                state.fullImageData == Data([1, 0x46])
        }
        XCTAssertTrue(replaced)
        let keys = await transport.fullImageKeys
        XCTAssertEqual(keys, ["new"],
                       "Provisional metadata must never authorize an original-image network request")
        await session.close()
    }

    func testVerifiedPageTracksShiftedSelectedIDAndRejectsRemovedSelection() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(5)
        let other = try item(6)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected, other]])
        let twoItems = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 2,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)])
        ])
        let shifted = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: twoItems),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: selected, page: [other, selected],
                                                               pageVerified: false),
                                         allowNetwork: true)
        _ = await shifted.state()
        let tracked = await waitUntil {
            let state = await shifted.state()
            return state.metadataVerified && state.item?.id == 5 && state.desiredLocation.pageOffset == 0
        }
        XCTAssertTrue(tracked)
        await shifted.close()

        let removedRoot = root(); defer { try? FileManager.default.removeItem(at: removedRoot) }
        let removedTransport = ViewerTransport()
        await removedTransport.configure(pages: [0: [other]])
        let removed = PhotoViewerSession(repository: try repository(root: removedRoot, transport: removedTransport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [
                                            TimelineSection(offset: 0, limit: 1,
                                                list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
                                         ])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected],
                                                               pageVerified: false),
                                         allowNetwork: true)
        _ = await removed.state()
        let rejected = await waitUntil {
            let state = await removed.state()
            if case .failure = state.metadataStatus { return state.item == nil && state.fullImageData == nil }
            return false
        }
        XCTAssertTrue(rejected)
        await removed.close()
    }

    func testVerifiedSeedWithoutSeedPageIgnoresProvisionalCachedMetadata() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let stale = try item(20, revision: "stale")
        let current = try item(20, revision: "current")
        let descriptor = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let snapshot = TimelineSnapshot(sections: [descriptor])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [current]], blockedPages: [0])
        let repository = try repository(root: cacheRoot, transport: transport)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        try await seedMetadataPage([stale], section: descriptor, repository: repository)

        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: current, pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let pageStarted = await waitUntil { await transport.pageCalls == [0] }
        XCTAssertTrue(pageStarted)
        try? await Task.sleep(for: .milliseconds(20))
        var state = await session.state()
        XCTAssertTrue(state.metadataVerified)
        XCTAssertEqual(state.item?.additional?.thumbnail?.cacheKey, "current")
        let enhancementStarted = await waitUntil { await transport.fullImageKeys == ["current"] }
        XCTAssertTrue(enhancementStarted)

        await transport.releasePage(0)
        let pageVerified = await waitUntil {
            let state = await session.state()
            return state.metadataVerified && state.item?.additional?.thumbnail?.cacheKey == "current"
        }
        XCTAssertTrue(pageVerified)
        state = await session.state()
        XCTAssertEqual(state.item?.id, 20)
        await session.close()
    }

    func testCachedOnlyNeighborRestartsSpeculativeValidationAfterPageVerification() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try [item(1), item(2), item(3), item(4)]
        let snapshot = snapshot()
        let transport = ViewerTransport()
        await transport.configure(pages: [0: Array(items[0...1]), 2: Array(items[2...3])],
                                  blockedPages: [2])
        let repository = try repository(root: cacheRoot, transport: transport)
        let namespace = CacheKey.namespace(server: server, account: credentials.username)
        try await seedMetadataPage(Array(items[2...3]), section: snapshot.sections[1], repository: repository)
        let neighborResource = try XCTUnwrap(items[2].fullImageResource(in: .space(.personal)))
        try await repository.store.put(CacheKey.fullImage(namespace: namespace, resource: neighborResource),
                                       kind: .fullImage, data: Data([3, 0x46]), validatedRun: nil)

        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...1]),
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let cachedNeighborRetained = await waitUntil {
            let count = await session.speculativeFullImageCount()
            let pageCalls = await transport.pageCalls
            return count >= 1 && pageCalls.contains(2)
        }
        XCTAssertTrue(cachedNeighborRetained)
        var calls = await transport.fullImageCalls
        XCTAssertFalse(calls.contains(3), "Provisional neighbor metadata permits cache access only")

        await transport.releasePage(2)
        let validationRestarted = await waitUntil { await transport.fullImageCalls.contains(3) }
        XCTAssertTrue(validationRestarted)
        calls = await transport.fullImageCalls
        XCTAssertEqual(calls.filter { $0 == 3 }.count, 1)
        await session.close()
    }

    func testLateResultsOfReplacedPageReadsAreRejected() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let seeded = try item(1), late = try item(1, revision: "late"), current = try item(1, revision: "current")
        let section = TimelineSection(offset: 0, limit: 1,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [current]], blockedPages: [0])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: seeded, page: [seeded], pageVerified: false),
                                         allowNetwork: true)
        _ = await session.state()
        let latePage = PhotoPageSnapshot(address: try DayPageAddress(section: section, collection: .library(.personal)),
                                         membershipRevision: 1, membershipVerified: true,
                                         slots: [PhotoItemSlot(itemID: 1, item: late, verified: true)])
        func rejectLateResults(of job: UUID) async {
            await session.receivePage(.value(latePage, verified: true), sectionIndex: 0, id: job)
            await session.receivePage(.failure(.unexpected("Late")), sectionIndex: 0, id: job)
            await session.finishPage(sectionIndex: 0, id: job)
            let state = await session.state()
            XCTAssertEqual(state.item?.additional?.thumbnail?.cacheKey, "key-1")
            XCTAssertFalse(state.metadataVerified)
            if case .ready(_, let failure?) = state.metadataStatus { XCTFail("Late failure shown: \(failure)") }
        }
        let first = await session.metadata.pageJobs[0]?.id
        await session.retry()
        let second = await session.metadata.pageJobs[0]?.id
        XCTAssertNotEqual(first, second)
        await rejectLateResults(of: try XCTUnwrap(first))
        await session.updateAllowNetwork(false)
        await rejectLateResults(of: try XCTUnwrap(second))
        await session.updateAllowNetwork(true)
        await rejectLateResults(of: try XCTUnwrap(second))

        await transport.releasePage(0)
        let replaced = await waitUntil {
            let state = await session.state()
            return state.metadataVerified && state.item?.additional?.thumbnail?.cacheKey == "current"
        }
        XCTAssertTrue(replaced, "The replacement read must still deliver")
        await session.close()
    }

    /// A viewer whose image cache is empty, after its cached reads ended and while its page is unverified.
    private func sessionAwaitingVerification(root cacheRoot: URL) async throws -> (PhotoViewerSession, ViewerTransport) {
        let selected = try item(14)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected]], blockedPages: [0])
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal), index: LibraryIndex(snapshot: oneSection),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected], pageVerified: false),
                                         allowNetwork: true)
        _ = await session.state()
        let missed = await waitUntil {
            let reading = await transport.pageCalls.contains(0)
            let images = await session.images
            return reading && images.fullTask == nil && images.thumbnailJobs.isEmpty
        }
        XCTAssertTrue(missed)
        return (session, transport)
    }

    func testCachedMissKeepsLoadingUntilMetadataIsVerified() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let (session, transport) = try await sessionAwaitingVerification(root: cacheRoot)
        let waiting = await session.state()
        XCTAssertFalse(waiting.metadataVerified)
        XCTAssertEqual(waiting.thumbnailStatus, .loading)
        XCTAssertEqual(waiting.fullImageStatus, .loading)
        await transport.releasePage(0)
        let loaded = await waitUntil { await session.state().fullImageData == Data([14, 0x46]) }
        XCTAssertTrue(loaded)
        await session.close()
    }

    func testCachedMissFailsWhenVerificationFails() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let (session, _) = try await sessionAwaitingVerification(root: cacheRoot)
        let job = await session.metadata.pageJobs[0]?.id
        await session.receivePage(.failure(.unexpected("Offline")), sectionIndex: 0, id: try XCTUnwrap(job))
        let state = await session.state()
        guard case .failure = state.thumbnailStatus, case .failure = state.fullImageStatus else {
            return XCTFail("Expected failures, got \(state.thumbnailStatus) and \(state.fullImageStatus)")
        }
        await session.close()
    }

    func testCachedOnlyMissRestartsWhenNetworkBecomesAllowed() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(14)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected]])
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: oneSection),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected],
                                                               pageVerified: true),
                                         allowNetwork: false)
        _ = await session.state()
        let honestMiss = await waitUntil {
            if case .failure = await session.state().fullImageStatus { return true }
            return false
        }
        XCTAssertTrue(honestMiss)
        let offlineCalls = await transport.fullImageCalls
        XCTAssertTrue(offlineCalls.isEmpty)
        await session.updateAllowNetwork(true)
        let loaded = await waitUntil { await session.state().fullImageData == Data([14, 0x46]) }
        XCTAssertTrue(loaded)
        await session.close()
    }
}

extension PhotoViewerAssetLifecycleTests {
    func testRetryPreservesLoadedImagesAndSelection() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(14)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected]])
        let snapshot = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected],
                                                               pageVerified: true),
                                         allowNetwork: true)
        let loaded = await waitUntil {
            let state = await session.state()
            return state.thumbnailData != nil && state.fullImageData != nil
        }
        XCTAssertTrue(loaded)
        let before = await session.state()
        await session.retry()
        let retried = await session.state()
        XCTAssertEqual(retried.selection, before.selection)
        XCTAssertEqual(retried.thumbnailData, before.thumbnailData)
        XCTAssertEqual(retried.fullImageData, before.fullImageData)
        await session.close()
    }

    func testMetadataResetKeepsSessionLoading() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(14)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [selected]])
        let repository = try repository(root: cacheRoot, transport: transport)
        let snapshot = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: repository, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected],
                                                               pageVerified: true),
                                         allowNetwork: true)
        let loaded = await waitUntil {
            let state = await session.state()
            return state.fullImageData != nil
        }
        XCTAssertTrue(loaded)

        // The viewer relocates into the rebuilt index; the session itself keeps its images.
        try await repository.clearMetadataCache()
        let state = await session.state()
        XCTAssertTrue(state.allowNetwork)
        XCTAssertNotNil(state.fullImageData)
        XCTAssertEqual(state.item?.id, 14)
        await session.close()
    }

    func testCloseBeforeEnhancementDelayPreventsExpensiveTransfers() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(14)
        let transport = ViewerTransport()
        let snapshot = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: snapshot),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: selected, page: [selected],
                                                               pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        await session.close()
        try await Task.sleep(for: .milliseconds(150))
        let state = await session.state()
        let thumbnails = await transport.thumbnailRequests
        let originals = await transport.fullImageCalls
        XCTAssertTrue(state.isClosed)
        XCTAssertTrue(thumbnails.isEmpty)
        XCTAssertTrue(originals.isEmpty)
        let speculativeThumbnails = await session.speculativeThumbnailCount()
        let speculativeOriginals = await session.speculativeFullImageCount()
        XCTAssertEqual(speculativeThumbnails, 0)
        XCTAssertEqual(speculativeOriginals, 0)
    }

    func testVideoUsesPreviewAndPublishesPlaybackResourceWithoutPhotoOriginal() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let video = try item(12, type: "video")
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [video]])
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: oneSection),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: video, page: [video], pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let preview = await waitUntil { await session.state().thumbnailData != nil }
        XCTAssertTrue(preview)
        let state = await session.state()
        XCTAssertEqual(state.videoResource?.variant, .original)
        XCTAssertEqual(state.fullImageStatus, .idle)
        let fullCalls = await transport.fullImageCalls
        XCTAssertTrue(fullCalls.isEmpty)
        await session.close()
    }

    func testLivePhotoLoadsStillImageInsteadOfReportingUnsupportedVideo() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let livePhoto = try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":15,"filename":"15.HEIC","time":1711929600,"type":"live","live_type":"live","additional":{"thumbnail":{"unit_id":15,"cache_key":"key-15","sm":"ready","m":"ready","xl":"ready"}}}
        """.utf8))
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [livePhoto]])
        let oneSection = TimelineSnapshot(sections: [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        ])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport), collection: .library(.personal),
                                         index: LibraryIndex(snapshot: oneSection),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: livePhoto, page: [livePhoto],
                                                               pageVerified: true),
                                         allowNetwork: true)

        let loaded = await waitUntil { await session.state().fullImageData == Data([15, 0x46]) }
        XCTAssertTrue(loaded)
        if case .unsupported(let message) = await session.state().fullImageStatus {
            XCTFail("Live Photo still image should load normally: \(message)")
        }
        let fullImageCalls = await transport.fullImageCalls
        XCTAssertEqual(fullImageCalls, [15])
        await session.close()
    }
}

final class PhotoViewerFavoriteTests: PhotoViewerSessionTestCase {
    func testFavoriteWriteUpdatesViewerRetainedPageAndDiskCache() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(31)
        let second = try item(32)
        let section = TimelineSection(offset: 0, limit: 2,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first, second]])
        let repo = try repository(root: cacheRoot, transport: transport)
        for await _ in await repo.page(section, collection: .library(.personal)) {}
        let window = LibraryPageWindow(repository: repo, collection: .library(.personal))
        await window.update(snapshot: TimelineSnapshot(sections: [section]), allowNetwork: true,
                            visible: [0], prefetch: [])
        let pageLoaded = await waitUntil { await window.retainedPages().first?.items.count == 2 }
        XCTAssertTrue(pageLoaded)
        let session = PhotoViewerSession(repository: repo, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first, second],
                                                               pageVerified: true), allowNetwork: true)
        _ = await session.state()
        let result = await session.toggleFavorite()
        guard case .success = result else { return XCTFail("Expected a successful write") }
        let favoredState = await session.state()
        XCTAssertTrue(favoredState.item?.isFavorite == true)
        let writes = await transport.favoriteWrites
        XCTAssertEqual(writes.count, 1)
        let badgeUpdated = await waitUntil { await window.retainedPages().first?.items.first?.isFavorite == true }
        XCTAssertTrue(badgeUpdated)
        let stored = try await repo.store.metadataPage(try DayPageAddress(section: section, collection: .library(.personal)), namespace: repo.personalMetadataNamespace, currentRun: repo.runID)?.completeItems ?? []
        XCTAssertTrue(stored[0].isFavorite)
        await session.toggleFavorite()
        let unfavoredState = await session.state()
        XCTAssertFalse(unfavoredState.item?.isFavorite == true)
        let badgeCleared = await waitUntil { await window.retainedPages().first?.items.first?.isFavorite == false }
        XCTAssertTrue(badgeCleared)
        await session.close()
        await window.cancelAll()
    }

    func testFavoriteFailurePreservesPreviousState() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(41)
        let section = TimelineSection(offset: 0, limit: 1,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first]])
        await transport.setFavoriteFailure(true)
        let repo = try repository(root: cacheRoot, transport: transport)
        let session = PhotoViewerSession(repository: repo, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first], pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let result = await session.toggleFavorite()
        guard case .failure = result else { return XCTFail("Expected a failed write, got \(String(describing: result))") }
        let state = await session.state()
        XCTAssertFalse(state.item?.isFavorite == true)
        XCTAssertFalse(state.favoriteUpdating)
        XCTAssertTrue(state.favoriteFailure?.contains("Favorite write failed") == true)
        await session.close()
    }

    /// The failed write repeated elsewhere, as Activity's Retry does, ends the error once it is confirmed.
    func testConfirmedRetryElsewhereClearsOnlyThatPhotosError() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = [try item(43), try item(44)]
        let section = TimelineSection(offset: 0, limit: 2,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: items])
        await transport.setFavoriteFailure(true)
        let repo = try repository(root: cacheRoot, transport: transport)
        for await _ in await repo.page(section, collection: .library(.personal)) {}
        let session = PhotoViewerSession(repository: repo, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: items[0], page: items, pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        _ = await session.toggleFavorite()
        await session.navigateNext()
        _ = await session.toggleFavorite()
        await session.navigatePrevious()
        var failure = await session.state().favoriteFailure
        XCTAssertNotNil(failure)

        // A retry that is only expected to succeed, and then fails, keeps the error.
        await transport.setFavoriteBlocked(true)
        let failing = Task { try await repo.setFavorite(itemID: 43, in: section, collection: .library(.personal), to: true) }
        let expected = await waitUntil { await session.state().item?.isFavorite == true }
        XCTAssertTrue(expected)
        failure = await session.state().favoriteFailure
        XCTAssertNotNil(failure)
        await transport.releaseFavoriteWrite()
        _ = try? await failing.value
        let rolledBack = await waitUntil { await session.state().item?.isFavorite == false }
        XCTAssertTrue(rolledBack)
        failure = await session.state().favoriteFailure
        XCTAssertNotNil(failure)

        await transport.setFavoriteFailure(false)
        try await repo.setFavorite(itemID: 43, in: section, collection: .library(.personal), to: true)
        let cleared = await waitUntil {
            let state = await session.state()
            return state.item?.isFavorite == true && state.favoriteFailure == nil
        }
        XCTAssertTrue(cleared)
        await session.navigateNext()
        let other = await session.state()
        XCTAssertEqual(other.item?.id, 44)
        XCTAssertNotNil(other.favoriteFailure)
        await session.close()
    }

    /// A favorite changed elsewhere after the viewer's own write is shown once it is read.
    func testVerifiedReadReplacesTheViewersEarlierFavorite() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(41)
        let section = TimelineSection(offset: 0, limit: 1,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first]])
        let repo = try repository(root: cacheRoot, transport: transport)
        for await _ in await repo.page(section, collection: .library(.personal)) {}
        let session = PhotoViewerSession(repository: repo, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first], pageVerified: true),
                                         allowNetwork: true)
        _ = await session.state()
        let observing = await waitUntil { await !repo.metadata.collectionObservers.isEmpty }
        XCTAssertTrue(observing)
        _ = await session.toggleFavorite()
        let favored = await session.state().item?.isFavorite
        XCTAssertEqual(favored, true)

        // The favorite feed reports that another client removed the favorite.
        let store = await repo.store
        let namespace = await repo.personalMetadataNamespace
        try await store.applyMetadataChanges(namespace: namespace, cursor: nil, replacements: [], deletedIDs: [],
                                             affectedDays: [], invalidateAll: false, favorites: [41: false],
                                             currentRun: repo.runID, admission: store.metadataAdmission(namespace))
        await repo.publishMetadataInvalidation(collection: .library(.personal))
        let updated = await waitUntil {
            let state = await session.state()
            return state.metadataVerified && state.item?.isFavorite == false
        }
        XCTAssertTrue(updated)
        await session.close()
    }

    /// A page whose read started before a favorite change cannot undo it; a later read can.
    func testEarlierReadDoesNotReplaceANewerFavorite() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(45)
        let section = TimelineSection(offset: 0, limit: 1,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first]], blockedPages: [0])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first], pageVerified: false),
                                         allowNetwork: true)
        _ = await session.state()
        let snapshot = PhotoPageSnapshot(address: try DayPageAddress(section: section, collection: .library(.personal)),
                                         membershipRevision: 1, membershipVerified: true,
                                         slots: [PhotoItemSlot(itemID: 45, item: first, verified: true)])
        func deliver() async throws {
            let job = await session.metadata.pageJobs[0]?.id
            await session.receivePage(.value(snapshot, verified: true), sectionIndex: 0,
                                      id: try XCTUnwrap(job))
        }
        await session.applyItemChanges(PhotoItemChange(items: [:], favoriteValues: [45: true]))
        try await deliver()
        var state = await session.state()
        XCTAssertTrue(state.metadataVerified)
        XCTAssertEqual(state.item?.isFavorite, true)

        await session.retry()
        await session.invalidateMetadataPages(MetadataCollectionInvalidation(days: nil))
        try await deliver()
        state = await session.state()
        XCTAssertEqual(state.item?.isFavorite, false)
        await session.close()
    }

    func testPendingFavoriteReplaysToLateSubscribersUntilConfirmed() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let section = TimelineSection(offset: 0, limit: 1,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let transport = ViewerTransport()
        await transport.setFavoriteBlocked(true)
        let repo = try repository(root: cacheRoot, transport: transport)

        let write = Task { try await repo.setFavorite(itemID: 51, in: section, collection: .library(.personal), to: true) }
        let started = await waitUntil { await transport.favoriteRequests.count == 1 }
        XCTAssertTrue(started)
        var changes = await repo.photoItemChanges().makeAsyncIterator()
        let replayed = await changes.next()
        XCTAssertEqual(replayed?.favoriteValues[51], true)
        XCTAssertEqual(replayed?.scope, .space(.personal))

        await transport.releaseFavoriteWrite()
        try await write.value
        let confirmed = await changes.next()
        XCTAssertEqual(confirmed?.favoriteValues[51], true)
        // Nothing is pending once the write is confirmed, so a new subscriber receives no replay.
        let late = await repo.photoItemChanges()
        let replay = Task { var iterator = late.makeAsyncIterator(); return await iterator.next() }
        try await Task.sleep(for: .milliseconds(50))
        replay.cancel()
        let lateChange = await replay.value
        XCTAssertNil(lateChange)
    }

    func testFavoriteWriteSurvivesViewerCloseAndUpdatesTimeline() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(61)
        let section = TimelineSection(offset: 0, limit: 1,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first]])
        await transport.setFavoriteBlocked(true)
        let repo = try repository(root: cacheRoot, transport: transport)
        for await _ in await repo.page(section, collection: .library(.personal)) {}
        let window = LibraryPageWindow(repository: repo, collection: .library(.personal))
        await window.update(snapshot: TimelineSnapshot(sections: [section]), allowNetwork: true,
                            visible: [0], prefetch: [])
        let pageLoaded = await waitUntil { await window.retainedPages().first?.items.count == 1 }
        XCTAssertTrue(pageLoaded)
        let session = PhotoViewerSession(repository: repo, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first],
                                                               pageVerified: true), allowNetwork: true)
        _ = await session.state()

        let toggle = Task { await session.toggleFavorite() }
        let writeStarted = await waitUntil { await transport.favoriteRequests.count == 1 }
        XCTAssertTrue(writeStarted)
        let viewerUpdatedBeforeResponse = await waitUntil {
            await session.state().item?.isFavorite == true
        }
        XCTAssertTrue(viewerUpdatedBeforeResponse)
        let timelineUpdatedBeforeResponse = await waitUntil {
            await window.retainedPages().first?.items.first?.isFavorite == true
        }
        XCTAssertTrue(timelineUpdatedBeforeResponse)
        await session.close()
        await transport.releaseFavoriteWrite()
        _ = await toggle.value

        let completedWrites = await transport.favoriteWrites.count
        XCTAssertEqual(completedWrites, 1)
        let timelineUpdated = await waitUntil {
            await window.retainedPages().first?.items.first?.isFavorite == true
        }
        XCTAssertTrue(timelineUpdated)
        let store = await repo.store
        let cached = try await store.metadataPage(try DayPageAddress(section: section, collection: .library(.personal)), namespace: repo.personalMetadataNamespace, currentRun: repo.runID)
        XCTAssertEqual(cached?.slots.first?.item?.isFavorite, true)
        await window.cancelAll()
    }

    func testFavoritePendingStateFollowsItsPhotoAcrossNavigation() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(63)
        let second = try item(64)
        let section = TimelineSection(offset: 0, limit: 2,
                                      list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 2)])
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first, second]])
        await transport.setFavoriteBlocked(true)
        let repo = try repository(root: cacheRoot, transport: transport)
        let session = PhotoViewerSession(repository: repo, collection: .library(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: [section])),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first, second],
                                                               pageVerified: true), allowNetwork: true)
        _ = await session.state()

        let firstToggle = Task { await session.toggleFavorite() }
        let firstRequestStarted = await waitUntil { await transport.favoriteRequests.count == 1 }
        XCTAssertTrue(firstRequestStarted)
        await session.navigateNext()
        let reachedSecond = await waitUntil {
            let state = await session.state()
            return state.item?.id == second.id && state.metadataVerified
        }
        XCTAssertTrue(reachedSecond)
        var state = await session.state()
        XCTAssertFalse(state.favoriteUpdating,
                       "A write for the previous photo must not disable the new selection")

        let secondToggle = Task { await session.toggleFavorite() }
        let secondUpdated = await waitUntil {
            let state = await session.state()
            return state.item?.id == second.id && state.item?.isFavorite == true && state.favoriteUpdating
        }
        XCTAssertTrue(secondUpdated)
        await session.navigatePrevious()
        let returnedToFirst = await waitUntil { await session.state().item?.id == first.id }
        XCTAssertTrue(returnedToFirst)
        state = await session.state()
        XCTAssertTrue(state.favoriteUpdating,
                      "Returning to the photo whose write is pending should disable only that photo")

        await transport.releaseFavoriteWrite()
        _ = await firstToggle.value
        _ = await secondToggle.value
        let writes = await transport.favoriteWrites.count
        XCTAssertEqual(writes, 2)
        await session.close()
    }

    func testFavoritesViewerNavigatesUsingFavoritesPages() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let first = try item(71).withFavorite(true)
        let second = try item(72).withFavorite(true)
        let sections = [
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)]),
            TimelineSection(offset: 0, limit: 1,
                            list: [TimelineDay(year: 2024, month: 4, day: 2, itemCount: 1)])
        ]
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first], 1: [second]])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .favorites(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: sections)),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0,
                                                               item: first, page: [first],
                                                               pageVerified: true), allowNetwork: true)
        _ = await session.state()
        await session.navigateNext()
        let reachedSecond = await waitUntil { await session.state().item?.id == second.id }
        XCTAssertTrue(reachedSecond)
        let collections = await transport.pageCollections
        XCTAssertFalse(collections.isEmpty)
        XCTAssertTrue(collections.allSatisfy { $0 == .favorites(.personal) })
        await session.close()
    }

    func testFavoritesViewerUsesPreWriteOffsetsWhileRemovalIsPending() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try (0..<254).map { try item(80 + $0).withFavorite(true) }
        let day = TimelineDay(year: 2024, month: 4, day: 3, itemCount: 254)
        let sections = [
            TimelineSection(offset: 0, limit: 250, list: [day]),
            TimelineSection(offset: 250, limit: 4, list: [day]),
        ]
        let transport = ViewerTransport()
        await transport.configure(pages: [250: Array(items[250...253])])
        await transport.setFavoriteBlocked(true)
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .favorites(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: sections)),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...249]),
                                                               pageVerified: true), allowNetwork: true)
        _ = await session.state()

        let toggle = Task { await session.toggleFavorite() }
        let writeStarted = await waitUntil { await transport.favoriteRequests.count == 1 }
        XCTAssertTrue(writeStarted)
        await session.navigate(by: 249)

        let reachedNextPage = await waitUntil { await session.state().item?.id == items[250].id }
        XCTAssertTrue(reachedNextPage)
        let calls = await transport.pageCalls
        XCTAssertTrue(calls.contains(250), "Pending removal must query the server's still-unmodified page offset")
        XCTAssertFalse(calls.contains(249), "Optimistic status must not be mistaken for committed membership")

        await transport.releaseFavoriteWrite()
        _ = await toggle.value
        await session.close()
    }

    func testFavoritesViewerReplansInflightPageWhenRemovalCommits() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let items = try (0..<254).map { try item(100 + $0).withFavorite(true) }
        let day = TimelineDay(year: 2024, month: 4, day: 3, itemCount: 254)
        let sections = [
            TimelineSection(offset: 0, limit: 250, list: [day]),
            TimelineSection(offset: 250, limit: 4, list: [day]),
        ]
        let transport = ViewerTransport()
        await transport.configure(pages: [249: Array(items[250...253]), 250: Array(items[250...253])],
                                  blockedPages: [250])
        await transport.setFavoriteBlocked(true)
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .favorites(.personal),
                                         index: LibraryIndex(snapshot: TimelineSnapshot(sections: sections)),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1,
                                                               item: items[1], page: Array(items[0...249]),
                                                               pageVerified: true), allowNetwork: true)
        _ = await session.state()

        let toggle = Task { await session.toggleFavorite() }
        let writeStarted = await waitUntil { await transport.favoriteRequests.count == 1 }
        XCTAssertTrue(writeStarted)
        await session.navigate(by: 249)
        let pendingPageStarted = await waitUntil { await transport.pageCalls.contains(250) }
        XCTAssertTrue(pendingPageStarted)

        await transport.releaseFavoriteWrite()
        _ = await toggle.value

        let reachedReplannedPage = await waitUntil { await session.state().item?.id == items[250].id }
        XCTAssertTrue(reachedReplannedPage,
                      "Committing membership must restart a page canceled under the pending translation")
        let calls = await transport.pageCalls
        XCTAssertTrue(calls.contains(249), "Committed removal should translate the original page past the tombstone")
        await session.close()
    }
}

final class PhotoViewerRelocationTests: PhotoViewerSessionTestCase {
    /// Items from `item(_:)` are captured on 2024-04-01 (UTC).
    private func index(_ days: [(day: Int, count: Int)]) -> LibraryIndex {
        LibraryIndex(snapshot: TimelineSnapshot(sections: days.map {
            TimelineSection(offset: 0, limit: $0.count,
                            list: [TimelineDay(year: 2024, month: 4, day: $0.day, itemCount: $0.count)])
        }))
    }

    func testRelocatedSeedFindsTheItemsDayInTheNewIndex() throws {
        let selected = try item(5)
        let previous = index([(1, 3)])
        let rebuilt = index([(3, 4), (1, 3)])
        let seed = try XCTUnwrap(PhotoViewerSeed.relocated(
            selected, at: PhotoViewerLocation(sectionIndex: 0, pageOffset: 2, ordinal: 2),
            in: .library(.personal), from: previous, to: rebuilt))
        XCTAssertEqual(seed.sectionIndex, 1)
        XCTAssertEqual(seed.pageOffset, 2)
        XCTAssertEqual(seed.item.id, 5)
    }

    func testRelocatedSeedFallsBackToNearestPositionWhenTheDayIsGone() throws {
        let selected = try item(5)
        let previous = index([(3, 2), (1, 3)])
        let rebuilt = index([(3, 2)])
        let seed = try XCTUnwrap(PhotoViewerSeed.relocated(
            selected, at: PhotoViewerLocation(sectionIndex: 1, pageOffset: 1, ordinal: 3),
            in: .library(.personal), from: previous, to: rebuilt))
        XCTAssertEqual(seed.sectionIndex, 0)
        XCTAssertEqual(seed.pageOffset, 1)
    }

    func testRelocatedSeedIsNilForAnEmptyIndex() throws {
        let selected = try item(5)
        XCTAssertNil(PhotoViewerSeed.relocated(
            selected, at: PhotoViewerLocation(sectionIndex: 0, pageOffset: 0, ordinal: 0),
            in: .library(.personal), from: index([(1, 1)]), to: index([])))
    }

    func testRelocatedSessionKeepsGenerationAndFindsShiftedItem() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(5)
        let other = try item(6)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [other, selected]])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal), index: index([(3, 2)]),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: selected),
                                         allowNetwork: true, relocatedFrom: 7)
        let initial = await session.state()
        XCTAssertEqual(initial.selection, PhotoViewerSelection(generation: 7, itemID: 5))
        let tracked = await waitUntil {
            let state = await session.state()
            return state.metadataVerified && state.item?.id == 5 && state.desiredLocation.pageOffset == 1
        }
        XCTAssertTrue(tracked)
        let state = await session.state()
        XCTAssertEqual(state.selection.generation, 7, "The same item keeps its images")
        await session.close()
    }

    func testRelocatedSessionShowsNearestItemWhenTheItemIsGone() async throws {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let selected = try item(5)
        let first = try item(6)
        let second = try item(7)
        let transport = ViewerTransport()
        await transport.configure(pages: [0: [first, second]])
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal), index: index([(3, 2)]),
                                         seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 1, item: selected),
                                         allowNetwork: true, relocatedFrom: 3)
        _ = await session.state()
        let moved = await waitUntil {
            let state = await session.state()
            return state.metadataVerified && state.item?.id == 7 && state.desiredLocation.pageOffset == 1
        }
        XCTAssertTrue(moved)
        await session.close()
    }

    /// One day split into server pages of 250 items.
    private func pagedDay(_ count: Int) -> LibraryIndex {
        let day = TimelineDay(year: 2024, month: 4, day: 3, itemCount: count)
        return LibraryIndex(snapshot: TimelineSnapshot(sections: stride(from: 0, to: count, by: 250).map {
            TimelineSection(offset: $0, limit: min(250, count - $0), list: [day])
        }))
    }

    /// Relocates `selected` from `ordinal` of a day with `previousCount` items into `items`.
    private func relocatedState(_ selected: PhotoItem, at ordinal: Int, of previousCount: Int,
                                in items: [PhotoItem]) async throws -> PhotoViewerState {
        let cacheRoot = root(); defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let transport = DayTransport(items: items)
        let previous = pagedDay(previousCount), rebuilt = pagedDay(items.count)
        let old = try XCTUnwrap(previous.location(forOrdinal: ordinal))
        let seed = try XCTUnwrap(PhotoViewerSeed.relocated(
            selected, at: PhotoViewerLocation(sectionIndex: old.sectionIndex, pageOffset: old.pageOffset, ordinal: ordinal),
            in: .library(.personal), from: previous, to: rebuilt))
        let session = PhotoViewerSession(repository: try repository(root: cacheRoot, transport: transport),
                                         collection: .library(.personal), index: rebuilt, seed: seed,
                                         allowNetwork: true, relocatedFrom: 3)
        _ = await session.state()
        let settled = await waitUntil { await session.state().metadataVerified }
        XCTAssertTrue(settled)
        let state = await session.state()
        await session.close()
        return state
    }

    private func dayItems(_ count: Int) throws -> [PhotoItem] {
        try (0..<count).map { try fixtureItem(item(1000 - $0), on: CaptureDay(year: 2024, month: 4, day: 3)) }
    }

    func testRelocatedSessionFollowsTheItemOntoALaterPage() async throws {
        let items = try dayItems(251)
        let state = try await relocatedState(items[250], at: 249, of: 250, in: items)
        XCTAssertEqual(state.selection, PhotoViewerSelection(generation: 3, itemID: items[250].id))
        XCTAssertEqual(state.desiredLocation, PhotoViewerLocation(sectionIndex: 1, pageOffset: 0, ordinal: 250))
    }

    func testRelocatedSessionFollowsTheItemOntoAnEarlierPage() async throws {
        let items = try dayItems(252)
        let state = try await relocatedState(items[250], at: 250, of: 252, in: Array(items.dropFirst()))
        XCTAssertEqual(state.item?.id, items[250].id)
        XCTAssertEqual(state.desiredLocation, PhotoViewerLocation(sectionIndex: 0, pageOffset: 249, ordinal: 249))
    }

    func testRelocatedSessionFollowsTheItemAcrossSeveralPages() async throws {
        let items = try dayItems(800)
        let state = try await relocatedState(items[760], at: 10, of: 50, in: items)
        XCTAssertEqual(state.item?.id, items[760].id)
        XCTAssertEqual(state.desiredLocation.ordinal, 760)
    }

    func testRelocatedSessionShowsNearestItemWhenNoPageOfTheDayHasIt() async throws {
        let items = try dayItems(600)
        let removed = try fixtureItem(item(5000), on: CaptureDay(year: 2024, month: 4, day: 3))
        let state = try await relocatedState(removed, at: 300, of: 601, in: items)
        XCTAssertEqual(state.item?.id, items[300].id)
        XCTAssertEqual(state.desiredLocation.ordinal, 300)
    }

    func testRelocatedSeedUsesTheIndexingDayInRecentlyAdded() throws {
        let selected = try JSONDecoder().decode(PhotoItem.self, from: Data(
            #"{"id":42,"time":1577836800,"indexed_time":1712102400000,"type":"photo"}"#.utf8))
        let previous = index([(3, 1), (2, 1)]), rebuilt = index([(4, 1), (3, 1), (2, 1)])
        let location = PhotoViewerLocation(sectionIndex: 0, pageOffset: 0, ordinal: 0)
        let seed = try XCTUnwrap(PhotoViewerSeed.relocated(selected, at: location, in: .recentlyAdded,
                                                           from: previous, to: rebuilt))
        XCTAssertEqual(seed.sectionIndex, 1)
        XCTAssertEqual(PhotoCollectionDescriptor.recentlyAdded.membershipDayID(for: selected), "2024-04-03")
        XCTAssertEqual(PhotoCollectionDescriptor.library(.personal).membershipDayID(for: selected), "2020-01-01")
    }
}
