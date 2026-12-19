import Foundation
import XCTest
@testable import SynologyAPI
@testable import PhotoCache

private actor UploadRefreshTransport: TestPhotosTransport {
    var catalogCalls = 0
    var folderCatalogCalls = 0
    var shouldFail = false
    func setFailure(_ value: Bool) { shouldFail = value }
    /// Like a new account on the NAS: uploads fail with API error 117 until the settings are read.
    var settingsReads = 0
    func userSettings() async throws -> PhotosUserSettings {
        settingsReads += 1
        return PhotosUserSettings(sharedSpaceAccess: .granted)
    }
    func settingsReadCount() -> Int { settingsReads }
    func login(credentials: SynologyCredentials) async throws {}
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        catalogCalls += 1
        return try CollectionDayCatalog(days: [], completeness: .complete)
    }
    func uploadPhoto(at url: URL, destination: PhotoUploadDestination, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoUploadResult {
        if shouldFail { throw SynologyAPIError.transport("uncertain fixture") }
        if settingsReads == 0 { throw SynologyAPIError.api(117) }
        return try JSONDecoder().decode(PhotoUploadResult.self, from: Data(#"{"action":"new","id":1,"unit_id":2}"#.utf8))
    }
    func readFolderCatalogBatch(folderID: Int64, offset: Int, limit: Int, space: PhotoSpace) async throws -> [DayTimelineEntry] {
        folderCatalogCalls += 1
        return []
    }
    var readyAfter = 2
    var itemReads = 0
    func setReadyAfter(_ value: Int) { readyAfter = value }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        itemReads += 1
        let state = itemReads >= readyAfter ? "ready" : "pending"
        return try ids.map { id in
            try JSONDecoder().decode(PhotoItem.self, from: Data(
                #"{"id":\#(id),"filename":"a.png","time":1,"type":"photo","additional":{"thumbnail":{"unit_id":2,"cache_key":"k","sm":"\#(state)","m":"\#(state)","xl":"\#(state)"}}}"#.utf8))
        }
    }
    func reads() -> Int { itemReads }
    func calls() -> Int { catalogCalls }
    func folderCalls() -> Int { folderCatalogCalls }
}

private actor AlbumUploadTransport: TestPhotosTransport {
    var uploads = 0
    var owner: Int64 = 1
    var albumReads = 0
    func setOwner(_ value: Int64) { owner = value }
    func login(credentials: SynologyCredentials) async throws {}
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { .init(diffVersion: 1, versionTime: 1) }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff { .init(cursor: cursor, modifiedItemIDs: [], deletedItemIDs: []) }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [], completeness: .complete)
    }
    func currentPhotosUserID() async throws -> Int64 { 1 }
    func album(id: Int64) async throws -> AlbumSummary { albumReads += 1; return AlbumSummary(id: id, name: "Fixture", itemCount: 0, type: "normal", ownerUserID: owner) }
    func albums() async throws -> [AlbumSummary] { [AlbumSummary(id: 77, name: "Fixture", itemCount: 0, type: "normal", ownerUserID: owner)] }
    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] { [] }
    func uploadPhoto(at url: URL, destination: PhotoUploadDestination, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoUploadResult {
        uploads += 1
        return try JSONDecoder().decode(PhotoUploadResult.self, from: Data(#"{"action":"ignore","id":1,"unit_id":2}"#.utf8))
    }
    func counts() -> (Int, Int) { (uploads, albumReads) }
}

/// Library days 2024-04-01...03 hold one item each; the upload adds item 10 on 2024-04-02,
/// which the Diff feed names once when `feed` is set and rejects otherwise.
private actor UploadDayTransport: TestPhotosTransport {
    let feed: Bool
    var uploaded = false
    init(feed: Bool) { self.feed = feed }
    func login(credentials: SynologyCredentials) async throws {}
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor {
        guard feed else { throw SynologyAPIError.api(103) }
        return .init(diffVersion: 1, versionTime: 1)
    }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        guard uploaded else { return .init(cursor: cursor, modifiedItemIDs: [], deletedItemIDs: []) }
        uploaded = false
        return .init(cursor: .init(diffVersion: cursor.diffVersion + 1, versionTime: cursor.versionTime + 1), modifiedItemIDs: [10], deletedItemIDs: [])
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        try ids.map { try uploadDayItem($0, time: 1712016000) }
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: (1...3).map { try CollectionDayCount(day: CaptureDay(year: 2024, month: 4, day: $0), count: 1) },
                                 completeness: .complete)
    }
    func uploadPhoto(at url: URL, destination: PhotoUploadDestination, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoUploadResult {
        uploaded = true
        return try JSONDecoder().decode(PhotoUploadResult.self, from: Data(#"{"action":"new","id":10,"unit_id":2}"#.utf8))
    }
}

private func uploadDayItem(_ id: Int64, time: Int64) throws -> PhotoItem {
    try JSONDecoder().decode(PhotoItem.self, from: Data(#"{"id":\#(id),"filename":"a.png","time":\#(time),"type":"photo"}"#.utf8))
}

final class PhotoUploadRefreshTests: XCTestCase, @unchecked Sendable {
    func testAlbumUploadVerifiesOwnershipAndRefreshesAlbum() async throws {
        let root = temporaryTestRoot("upload-album")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AlbumUploadTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
        let result = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .album(77), progress: { _ in })
        XCTAssertEqual(result.action, "ignore")
        let (uploads, reads) = await transport.counts()
        XCTAssertEqual(uploads, 1)
        XCTAssertGreaterThanOrEqual(reads, 2)
        await transport.setOwner(2)
        do {
            _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .album(77), progress: { _ in })
            XCTFail("Expected ownership rejection")
        } catch { }
        let (after, _) = await transport.counts()
        XCTAssertEqual(after, 1)
    }
    /// A new account's first upload succeeds because the settings are read once beforehand.
    func testFirstUploadReadsTheAccountSettingsOnce() async throws {
        let root = temporaryTestRoot("upload-settings")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = UploadRefreshTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
        for _ in 0..<2 {
            let result = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .timeline(.personal), progress: { _ in })
            XCTAssertEqual(result.action, "new")
        }
        let reads = await transport.settingsReadCount()
        XCTAssertEqual(reads, 1)
    }

    func testSuccessAndUncertainFailureBothRefreshTheSharedLibrary() async throws {
        let root = temporaryTestRoot("upload-refresh")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = UploadRefreshTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
        _ = try await repository.verifiedTimelineSnapshot(collection: .library(.shared))
        let before = await transport.calls()
        _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .timeline(.shared), progress: { _ in })
        let after = await transport.calls()
        XCTAssertGreaterThan(after, before)
        await transport.setFailure(true)
        do {
            _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .timeline(.shared), progress: { _ in })
            XCTFail("Expected uncertain upload failure")
        } catch { }
        let afterFailure = await transport.calls()
        XCTAssertGreaterThan(afterFailure, after)
    }
    func testFolderUploadRefreshesTheFolderAndItsLibrary() async throws {
        let root = temporaryTestRoot("upload-folder")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = UploadRefreshTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
        _ = try await repository.verifiedTimelineSnapshot(collection: .library(.shared))
        _ = try await repository.verifiedTimelineSnapshot(collection: .folder(1568, space: .shared))
        let open = await repository.timelineRefreshes(collection: .folder(1568, space: .shared))
        defer { withExtendedLifetime(open) {} }
        let libraryBefore = await transport.calls()
        let foldersBefore = await transport.folderCalls()
        _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .folder(1568, space: .shared), progress: { _ in })
        let foldersAfter = await transport.folderCalls()
        let libraryAfter = await transport.calls()
        XCTAssertGreaterThan(foldersAfter, foldersBefore)
        XCTAssertGreaterThan(libraryAfter, libraryBefore)
        await transport.setFailure(true)
        do {
            _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .folder(1568, space: .shared), progress: { _ in })
            XCTFail("Expected uncertain upload failure")
        } catch { }
        let foldersFailed = await transport.folderCalls()
        XCTAssertGreaterThan(foldersFailed, foldersAfter)
    }

    /// A library can upload to a large folder that nobody is looking at: the upload does not
    /// list it, but opening it afterwards does.
    func testUploadToAClosedFolderLeavesItsRereadToOpeningIt() async throws {
        let root = temporaryTestRoot("upload-closed-folder")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = UploadRefreshTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
        let folder = PhotoCollectionDescriptor.folder(1568, space: .personal)
        _ = try await repository.verifiedTimelineSnapshot(collection: folder)
        let before = await transport.folderCalls()
        let libraryBefore = await transport.calls()
        _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .folder(1568, space: .personal), progress: { _ in })
        let uploaded = await transport.folderCalls()
        XCTAssertEqual(uploaded, before)
        let libraryAfter = await transport.calls()
        XCTAssertGreaterThan(libraryAfter, libraryBefore)
        _ = try await repository.verifiedTimelineSnapshot(collection: folder)
        let opened = await transport.folderCalls()
        XCTAssertGreaterThan(opened, uploaded)
    }

    private func libraryDaysVerifiedAfterUpload(feed: Bool) async throws -> (before: [Int: Bool], after: [Int: Bool]) {
        let root = temporaryTestRoot("upload-days")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root,
                                                    transport: UploadDayTransport(feed: feed))
        // The first reconciliation starts a reset epoch (or disables the feed); seed after it.
        try await repository.reconcileMetadataSource()
        let runID = await repository.runID
        func section(_ day: Int) -> TimelineSection {
            TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 4, day: day, itemCount: 1)])
        }
        for day in 1...3 {
            try await seedMetadataPage([try uploadDayItem(Int64(day), time: 1711929600 + Int64(day - 1) * 86_400)], section: section(day),
                                       repository: repository, validatedRun: runID)
        }
        func verified() async throws -> [Int: Bool] {
            let store = await repository.store
            let namespace = await repository.personalMetadataNamespace
            var result: [Int: Bool] = [:]
            for day in 1...3 {
                let address = try DayPageAddress(section: section(day), collection: .library(.personal))
                result[day] = try await store.metadataPage(address, namespace: namespace, currentRun: runID)?.membershipVerified
            }
            return result
        }
        let before = try await verified()
        _ = try await repository.uploadPhoto(at: URL(fileURLWithPath: "/fixture.png"), destination: .timeline(.personal), progress: { _ in })
        return (before, try await verified())
    }

    func testUploadWithWorkingFeedRereadsOnlyTheUploadedDay() async throws {
        let (before, after) = try await libraryDaysVerifiedAfterUpload(feed: true)
        XCTAssertEqual(before, [1: true, 2: true, 3: true])
        XCTAssertEqual(after, [1: true, 2: false, 3: true])
    }

    func testUploadWithoutFeedRereadsTheWholeLibrary() async throws {
        let (before, after) = try await libraryDaysVerifiedAfterUpload(feed: false)
        XCTAssertEqual(before, [1: true, 2: true, 3: true])
        XCTAssertEqual(after, [1: false, 2: false, 3: false])
    }

    func testThumbnailPollRefreshesOnceReadyAndStopsOnItsSchedule() async throws {
        let root = temporaryTestRoot("upload-thumbnail-poll")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = UploadRefreshTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
        _ = try await repository.verifiedTimelineSnapshot(collection: .folder(1568, space: .shared))
        let open = await repository.timelineRefreshes(collection: .folder(1568, space: .shared))
        defer { withExtendedLifetime(open) {} }
        let destination = PhotoUploadDestination.folder(1568, space: .shared)
        let delays = Array(repeating: Duration.milliseconds(1), count: 4)
        let foldersBefore = await transport.folderCalls()
        let ready = try await repository.refreshWhenUploadedThumbnailsAreReady(itemIDs: [1], destination: destination, delays: delays)
        XCTAssertTrue(ready)
        let readsWhenReady = await transport.reads()
        XCTAssertEqual(readsWhenReady, 2)
        let foldersAfter = await transport.folderCalls()
        XCTAssertGreaterThan(foldersAfter, foldersBefore)

        await transport.setReadyAfter(100)
        let never = try await repository.refreshWhenUploadedThumbnailsAreReady(itemIDs: [1], destination: destination, delays: delays)
        XCTAssertFalse(never)
        let readsAfterNever = await transport.reads()
        XCTAssertEqual(readsAfterNever, readsWhenReady + delays.count)
        let foldersNever = await transport.folderCalls()
        XCTAssertEqual(foldersNever, foldersAfter)

        let task = Task { try await repository.refreshWhenUploadedThumbnailsAreReady(itemIDs: [1], destination: destination, delays: [.seconds(60)]) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
    }
}
