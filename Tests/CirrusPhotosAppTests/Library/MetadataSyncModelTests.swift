import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

/// The background sync requeues only a collection whose timeline changed; a metadata reset
/// starts a full pass.
@MainActor
final class MetadataSyncModelTests: XCTestCase {
    private func makeSync() async throws -> (LibraryModel, MetadataSyncModel, SyncTransport, CachedPhotosRepository, URL) {
        let root = temporaryTestRoot("MetadataSyncModel")
        let transport = try SyncTransport()
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel()
        sync.configure(library: library)
        await library.load()
        let repository = try XCTUnwrap(library.repository)
        return (library, sync, transport, repository, root)
    }

    /// Every collection was loaded, discovery ended and no retry or Activity entry is pending.
    private func passFinished(_ sync: MetadataSyncModel, _ library: LibraryModel) -> Bool {
        let albums: [PhotoCollectionDescriptor] = [.album(54), .album(55)]
        return albums.allSatisfy { sync.collections[$0]?.state == .done }
            && sync.collections.values.allSatisfy { $0.state == .done && $0.verified == $0.total }
            && !sync.progress.discovery.running && !sync.progress.running && sync.progress.nextRetry == nil
            && !library.activity.entries.contains { $0.kind == .metadataSync }
    }

    private func addItem8ToAlbum54(_ repository: CachedPhotosRepository, _ library: LibraryModel) async throws {
        try await repository.addItems([8], toAlbum: 54)
        library.refreshAfterAlbumWrite(kind: .add, albumID: 54)
    }

    func testAlbumChangeAfterAFinishedPassLoadsOnlyThatAlbum() async throws {
        let (library, sync, transport, repository, root) = try await makeSync()
        defer { try? FileManager.default.removeItem(at: root) }
        let finished = await waitUntil(timeout: .seconds(10)) { @MainActor in self.passFinished(sync, library) }
        XCTAssertTrue(finished)
        let before = await transport.counts()
        let progressBefore = sync.progress

        await transport.block(.album(54), day: 21)
        try await addItem8ToAlbum54(repository, library)
        let held = await waitUntil(timeout: .seconds(10)) { await transport.isWaiting(.album(54), day: 21) }
        XCTAssertTrue(held)

        // Only the album is loading: one bar with its own sections; the totals grow by its new day.
        let entry = try XCTUnwrap(library.activity.entries.first { $0.kind == .metadataSync })
        XCTAssertEqual(entry.stages.count, 1)
        XCTAssertTrue(entry.stages.first?.title.hasSuffix(" of 2 sections") == true, entry.stages.first?.title ?? "")
        XCTAssertEqual(sync.collections[.album(54)]?.total, 2)
        XCTAssertEqual(sync.progress.total, progressBefore.total + 1)
        XCTAssertEqual(sync.progress.discovery, progressBefore.discovery)
        XCTAssertEqual(sync.collections[.album(55)]?.state, .done)

        await transport.release(.album(54), day: 21)
        let loaded = await waitUntil(timeout: .seconds(10)) { @MainActor in
            self.passFinished(sync, library) && sync.collections[.album(54)]?.verified == 2
        }
        XCTAssertTrue(loaded)
        let after = await transport.counts()
        XCTAssertEqual(Set(after.pages.dropFirst(before.pages.count)), [.album(54)])
        XCTAssertEqual(after.folderListings, before.folderListings, "no discovery")
        XCTAssertEqual(after.catalogs, before.catalogs, "no library timeline read")
        XCTAssertEqual(after.albumScans[55], before.albumScans[55], "no other album read")
        XCTAssertEqual(sync.progress.total, progressBefore.total + 1)
        XCTAssertEqual(sync.progress.verified, sync.progress.total)
        XCTAssertEqual(sync.progress.discovery, progressBefore.discovery)
    }

    func testAlbumChangeDuringItsLoadRestartsItWithTheNewTimeline() async throws {
        let root = temporaryTestRoot("MetadataSyncModel")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = try SyncTransport()
        await transport.block(.album(54), day: 20)
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel()
        sync.configure(library: library)
        await library.load()
        let repository = try XCTUnwrap(library.repository)

        let held = await waitUntil(timeout: .seconds(10)) { await transport.isWaiting(.album(54), day: 20) }
        XCTAssertTrue(held)
        XCTAssertEqual(sync.collections[.album(54)]?.total, 1)
        try await addItem8ToAlbum54(repository, library)
        let requeued = await waitUntil(timeout: .seconds(10)) { @MainActor in sync.collections[.album(54)]?.total == 2 }
        XCTAssertTrue(requeued)
        await transport.release(.album(54), day: 20)

        let finished = await waitUntil(timeout: .seconds(10)) { @MainActor in
            self.passFinished(sync, library) && sync.collections[.album(54)]?.verified == 2
        }
        XCTAssertTrue(finished)
        let counts = await transport.counts()
        // One discovery: each space's root folder was listed once and the other album scanned once.
        XCTAssertEqual(counts.folderListings, 2)
        XCTAssertEqual(counts.albumScans[55], 1)
        XCTAssertEqual(counts.pages.filter { $0 == .album(55) }.count, 1)
        XCTAssertEqual(counts.pages.filter { $0 == .library(.personal) }.count, 1)
        XCTAssertEqual(sync.progress.verified, sync.progress.total)
    }

    /// A shown album that keeps failing loses its precedence until the next pass.
    func testFailingShownCollectionDoesNotStarveTheOthers() async throws {
        let root = temporaryTestRoot("MetadataSyncModel")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = try SyncTransport()
        await transport.fail(.album(55), day: 20)
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel()
        sync.setFocus(.album(55))
        sync.configure(library: library)
        await library.load()
        let waiting = await waitUntil(timeout: .seconds(3)) { @MainActor in
            sync.progress.nextRetry != nil && sync.collections[.album(54)]?.state == .done
        }
        let pages = await transport.counts().pages
        sync.end()
        XCTAssertTrue(waiting, "the others load and the failed album waits for a retry")
        XCTAssertLessThanOrEqual(pages.filter { $0 == .album(55) }.count, 2)
    }

    func testMetadataResetStartsAFullPass() async throws {
        let (library, sync, transport, _, root) = try await makeSync()
        defer { try? FileManager.default.removeItem(at: root) }
        let finished = await waitUntil(timeout: .seconds(10)) { @MainActor in self.passFinished(sync, library) }
        XCTAssertTrue(finished)
        let before = await transport.counts()

        await library.revalidateAllMetadata()
        let rediscovered = await waitUntil(timeout: .seconds(10)) { await transport.counts().folderListings > before.folderListings }
        XCTAssertTrue(rediscovered)
        let again = await waitUntil(timeout: .seconds(10)) { @MainActor in self.passFinished(sync, library) }
        XCTAssertTrue(again)
        let after = await transport.counts()
        let reread = after.pages.dropFirst(before.pages.count)
        XCTAssertTrue(reread.contains(.library(.personal)))
        XCTAssertTrue(reread.contains(.album(54)))
        XCTAssertTrue(reread.contains(.album(55)))
    }

    func testAlbumChangeWhileWaitingToRetryLoadsAtOnceAndKeepsTheRetry() async throws {
        let root = temporaryTestRoot("MetadataSyncModel")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = try SyncTransport()
        await transport.fail(.album(55), day: 20)
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel()
        sync.configure(library: library)
        await library.load()
        let repository = try XCTUnwrap(library.repository)
        let waiting = await waitUntil(timeout: .seconds(10)) { @MainActor in
            sync.progress.nextRetry != nil && sync.collections[.album(54)]?.state == .done
        }
        XCTAssertTrue(waiting)
        let retry = sync.progress.nextRetry
        let before = await transport.counts()

        try await addItem8ToAlbum54(repository, library)
        let loaded = await waitUntil(timeout: .seconds(10)) { @MainActor in
            sync.collections[.album(54)]?.verified == 2 && !sync.progress.running
        }
        XCTAssertTrue(loaded)
        let after = await transport.counts()
        XCTAssertEqual(Set(after.pages.dropFirst(before.pages.count)), [.album(54)])
        XCTAssertEqual(after.folderListings, before.folderListings)
        XCTAssertEqual(sync.progress.nextRetry, retry, "the failed album still retries on schedule")
        XCTAssertFalse(library.activity.entries.contains { $0.kind == .metadataSync })
    }

    func testLostNASPausesTheSyncInPlaceAndAProbeResumesIt() async throws {
        let root = temporaryTestRoot("MetadataSyncModel")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = try SyncTransport()
        await transport.block(.album(54), day: 20)
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel(firstProbeDelay: .milliseconds(100))
        sync.configure(library: library)
        await library.load()

        let held = await waitUntil(timeout: .seconds(10)) { await transport.isWaiting(.album(54), day: 20) }
        XCTAssertTrue(held)
        await transport.setOffline(true)
        await transport.release(.album(54), day: 20)

        // The album's read failed with the NAS gone: the sync waits and says why.
        let paused = await waitUntil(timeout: .seconds(10)) { @MainActor in
            sync.progress.paused
                && library.activity.entries.first { $0.kind == .metadataSync }?.status == MetadataSyncModel.pausedStatus
        }
        XCTAssertTrue(paused)
        XCTAssertNotEqual(sync.collections[.album(54)]?.state, .done)
        XCTAssertNil(sync.progress.nextRetry, "a pause is not a retry round")
        let disconnected = await waitUntil(timeout: .seconds(10)) { @MainActor in
            library.connectionState == .failed(label: "NAS unreachable", detail: "The NAS can't be reached.")
        }
        XCTAssertTrue(disconnected, "signed in, but no longer shown as connected")
        XCTAssertTrue(library.activity.notices.contains { $0.title == "NAS unreachable" })

        // Nothing else asks the NAS; only the probe finds it answering again.
        await transport.setOffline(false)
        let finished = await waitUntil(timeout: .seconds(10)) { @MainActor in self.passFinished(sync, library) }
        XCTAssertTrue(finished)
        XCTAssertFalse(sync.progress.paused)
        XCTAssertEqual(library.connectionState, .connected)
        XCTAssertTrue(library.activity.notices.contains { $0.title == "Connected to the NAS again" })
        XCTAssertEqual(sync.progress.verified, sync.progress.total)
        let counts = await transport.counts()
        XCTAssertEqual(counts.folderListings, 2, "the same pass resumed; discovery did not start again")
        XCTAssertGreaterThan(counts.probes, 0)
    }

    func testLostNASDuringFolderDiscoveryReadsTheFolderAgainOnceItAnswers() async throws {
        let root = temporaryTestRoot("MetadataSyncModel")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = try SyncTransport()
        await transport.blockFolders(.personal)
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel(firstProbeDelay: .milliseconds(100))
        sync.configure(library: library)
        await library.load()

        let held = await waitUntil(timeout: .seconds(10)) { await transport.foldersWaiting(.personal) }
        XCTAssertTrue(held)
        await transport.setOffline(true)
        await transport.releaseFolders(.personal)
        let paused = await waitUntil(timeout: .seconds(10)) { @MainActor in sync.progress.paused }
        XCTAssertTrue(paused)
        XCTAssertTrue(sync.progress.discovery.running, "discovery waits instead of ending")

        await transport.setOffline(false)
        let finished = await waitUntil(timeout: .seconds(10)) { @MainActor in self.passFinished(sync, library) }
        XCTAssertTrue(finished)
        XCTAssertEqual(sync.progress.discovery.checked, sync.progress.discovery.known)
        let counts = await transport.counts()
        XCTAssertEqual(counts.folderListings, 2, "each root listed once successfully, in one pass")
    }

    /// Without Shared Space permission the NAS refuses Shared timelines and the Shared folder
    /// root with API error 801. The pass settles without them instead of retrying.
    func testRefusedSharedSpaceSettlesThePass() async throws {
        let root = temporaryTestRoot("MetadataSyncModel")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = try SyncTransport()
        await transport.denySharedSpace()
        let session = AppSession(preferences: AppPreferences()) { _ in
            try CachedPhotosRepository(
                credentials: .init(username: "metadata-sync", password: "unused"),
                baseURL: URL(string: "https://metadata-sync.example.invalid")!,
                cacheRoot: root,
                transport: transport
            )
        }
        let library = LibraryModel(session: session)
        let sync = MetadataSyncModel()
        sync.configure(library: library)
        await library.load()

        let finished = await waitUntil(timeout: .seconds(10)) { @MainActor in self.passFinished(sync, library) }
        XCTAssertTrue(finished, "no retry is scheduled")
        XCTAssertTrue(library.timelineDenied(for: .library(.shared)))
        XCTAssertTrue(library.timelineDenied(for: .favorites(.shared)))
        XCTAssertEqual(sync.progress.discovery.checked, sync.progress.discovery.known)
        XCTAssertNil(sync.collections[.library(.shared)])
        let counts = await transport.counts()
        XCTAssertEqual(counts.folderListings, 1, "only the Personal root is listed")
    }
}

/// Library and Favorites hold item 7 on 20 January; albums 54 and 55 hold item 7, and an add
/// puts item 8 (21 January) into album 54. Each space has one empty root folder.
private actor SyncTransport: TestPhotosTransport {
    struct Counts {
        var pages: [PhotoCollectionDescriptor] = []
        var catalogs = 0
        var folderListings = 0
        var albumScans: [Int64: Int] = [:]
        var probes = 0
    }

    private let item7: PhotoItem
    private let item8: PhotoItem
    private var members: [Int64: [PhotoItem]]
    private var recorded = Counts()
    private var blocked: Set<String> = []
    private var waiting: Set<String> = []
    private var failing: Set<String> = []
    private let gate = TestReleaseGate<String>()
    private var offline = false
    private var sharedSpaceDenied = false
    private var reportedReachable = true
    private var reachabilityHandler: (@Sendable (Bool) -> Void)?

    init() throws {
        item7 = try Self.item(id: 7, time: 1_737_374_400)
        item8 = try Self.item(id: 8, time: 1_737_460_800)
        members = [54: [item7], 55: [item7]]
    }

    private static func item(id: Int64, time: Int64) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(id).JPG","time":\(time),"type":"photo"}
        """.utf8))
    }

    private static func key(_ collection: PhotoCollectionDescriptor, day: Int) -> String { "\(collection)/\(day)" }

    func counts() -> Counts { recorded }
    func block(_ collection: PhotoCollectionDescriptor, day: Int) { blocked.insert(Self.key(collection, day: day)) }
    func release(_ collection: PhotoCollectionDescriptor, day: Int) async {
        blocked.remove(Self.key(collection, day: day))
        await gate.release(Self.key(collection, day: day))
    }
    func isWaiting(_ collection: PhotoCollectionDescriptor, day: Int) -> Bool { waiting.contains(Self.key(collection, day: day)) }
    func fail(_ collection: PhotoCollectionDescriptor, day: Int) { failing.insert(Self.key(collection, day: day)) }
    func setOffline(_ offline: Bool) { self.offline = offline }
    /// Answers Shared timelines and the Shared folder root with API error 801.
    func denySharedSpace() { sharedSpaceDenied = true }
    func blockFolders(_ space: PhotoSpace) { blocked.insert("folders/\(space)") }
    func releaseFolders(_ space: PhotoSpace) async {
        blocked.remove("folders/\(space)")
        await gate.release("folders/\(space)")
    }
    func foldersWaiting(_ space: PhotoSpace) -> Bool { waiting.contains("folders/\(space)") }
    func onReachabilityChange(_ handler: @escaping @Sendable (Bool) -> Void) async { reachabilityHandler = handler }

    /// Like the client: while offline every request fails and reports the NAS unreachable; the
    /// first answer afterwards reports it reachable.
    private func answer() throws {
        guard offline else {
            if !reportedReachable { reportedReachable = true; reachabilityHandler?(true) }
            return
        }
        if reportedReachable { reportedReachable = false; reachabilityHandler?(false) }
        throw URLError(.notConnectedToInternet)
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try answer()
        if sharedSpaceDenied, collection.space == .shared { throw SynologyAPIError.api(801) }
        recorded.catalogs += 1
        let section = TimelineSection(offset: 0, limit: 1, list: [.init(year: 2025, month: 1, day: 20, itemCount: 1)])
        return try fixtureDayCatalog(TimelineSnapshot(sections: [section]), initial: initial)
    }

    func albums() async throws -> [AlbumSummary] {
        try answer()
        return [try summary(54, name: "Trip"), try summary(55, name: "Archive")]
    }

    func album(id: Int64) async throws -> AlbumSummary {
        try answer()
        return try summary(id, name: id == 54 ? "Trip" : "Archive")
    }

    private func summary(_ id: Int64, name: String) throws -> AlbumSummary {
        try JSONDecoder().decode(AlbumSummary.self, from: Data("""
        {"id":\(id),"name":"\(name)","item_count":\(members[id]?.count ?? 0),"type":"normal","owner_user_id":1}
        """.utf8))
    }

    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry] {
        try answer()
        recorded.albumScans[albumID, default: 0] += 1
        let entries = (members[albumID] ?? []).map { DayTimelineEntry(id: $0.id, time: $0.time) }
        return Array(entries.dropFirst(offset).prefix(limit))
    }

    func addItems(_ itemIDs: [Int64], toAlbum id: Int64) async throws {
        if itemIDs.contains(8), members[id]?.contains(where: { $0.id == 8 }) == false { members[id]?.append(item8) }
    }

    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        let collection = request.collection
        recorded.pages.append(collection)
        let key = Self.key(collection, day: request.newestDay.day)
        if blocked.contains(key) {
            waiting.insert(key)
            defer { waiting.remove(key) }
            try await gate.wait(for: key)
        }
        try answer()
        if failing.contains(key) { throw URLError(.timedOut) }
        let items = collection.albumID.map { members[$0] ?? [] } ?? [item7]
        let matching = items.filter { $0.time >= request.oldestDay.startTime && $0.time <= request.newestDay.endTime }
            .sorted { $0.time > $1.time }
        return CollectionBatchResult(items: Array(matching.dropFirst(request.offset).prefix(request.limit)), profile: fields)
    }

    func folder(id: Int64, space: PhotoSpace) async throws -> FolderSummary {
        if !reportedReachable { recorded.probes += 1 }
        try answer()
        if sharedSpaceDenied, space == .shared { throw SynologyAPIError.api(801) }
        return try JSONDecoder().decode(FolderSummary.self, from: Data(#"{"id":1,"parent":0,"name":"/"}"#.utf8))
    }

    func folders(parentID: Int64, space: PhotoSpace) async throws -> [FolderSummary] {
        let key = "folders/\(space)"
        if blocked.contains(key) {
            waiting.insert(key)
            defer { waiting.remove(key) }
            try await gate.wait(for: key)
        }
        try answer()
        recorded.folderListings += 1
        return []
    }

    func readFolderCatalogBatch(folderID: Int64, offset: Int, limit: Int, space: PhotoSpace) async throws -> [DayTimelineEntry] {
        try answer()
        return []
    }
}
