import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

/// Personal Library with one day of three photos.
private actor PreloadTransport: TestPhotosTransport {
    var failsPages = false
    var failingThumbnails: Set<Int64> = []
    private(set) var requestedSizes: [ThumbnailSize] = []
    let gate: TestReleaseGate<ThumbnailSize>

    init(released: Set<ThumbnailSize> = Set(ThumbnailSize.allCases)) { gate = TestReleaseGate(released: released) }

    func setFailsPages(_ fails: Bool) { failsPages = fails }
    func setFailingThumbnails(_ ids: Set<Int64>) { failingThumbnails = ids }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [CollectionDayCount(day: CaptureDay(year: 2024, month: 1, day: 1), count: 3)],
                                 completeness: .complete)
    }

    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        if failsPages { throw SynologyAPIError.api(100) }
        return try fixtureBatch((1...3).map { try Self.item($0) }, request: request, fields: fields)
    }

    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, space: PhotoSpace) async throws -> Data {
        requestedSizes.append(size)
        try await gate.wait(for: size)
        if failingThumbnails.contains(descriptor.unitID) { throw SynologyAPIError.api(100) }
        return Data("\(size.rawValue)-\(descriptor.unitID)".utf8)
    }

    static func item(_ id: Int) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"time":1704067200,"type":"photo","additional":{"thumbnail":{"unit_id":\(id),"cache_key":"key-\(id)","sm":"ready","m":"ready","xl":"ready"}}}
        """.utf8))
    }
}

@MainActor
final class ThumbnailPreloadModelTests: XCTestCase {
    private struct Fixture {
        let transport: PreloadTransport
        let repository: CachedPhotosRepository
        let preferences: AppPreferences
        let library: LibraryModel
        let preload: ThumbnailPreloadModel
        @MainActor var activity: ActivityCenter { library.activity }
        @MainActor var saved: ThumbnailPreloadModel.Request? { preload.savedRequest(namespace: repository.namespace) }

        @MainActor func start() {
            preload.start(library: library, targets: ThumbnailPreloadTargets(library: library, includesSharedSpace: false),
                          selection: ThumbnailDaySelection(earliest: "2024-01-01", latest: "2024-01-01"))
        }

        func cachedCount(_ size: ThumbnailSize) async throws -> Int {
            var count = 0
            for id in 1...3 {
                let descriptor = try XCTUnwrap(PreloadTransport.item(id).additional?.thumbnail)
                let identity = CacheKey.thumbnailIdentity(scope: .space(.personal), namespace: repository.namespace,
                                                          descriptor: descriptor, size: size, collection: .library(.personal))
                if try await repository.store.getThumbnail(identity) != nil { count += 1 }
            }
            return count
        }
    }

    private func fixture(_ transport: PreloadTransport = PreloadTransport(), budget: Int64 = 100_000_000) async throws -> Fixture {
        let root = temporaryTestRoot("ThumbnailPreloadModel")
        let suite = "ThumbnailPreloadModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    budget: budget, cacheRoot: root, transport: transport)
        let preferences = AppPreferences(defaults: defaults)
        let library = LibraryModel(repository: repository, preferences: preferences)
        library.ensureCollectionLoaded(.library(.personal))
        let verified = await waitUntil { library.timelineVerified(for: .library(.personal)) }
        XCTAssertTrue(verified)
        return Fixture(transport: transport, repository: repository, preferences: preferences, library: library,
                       preload: ThumbnailPreloadModel(defaults: defaults))
    }

    func testFailedDownloadStaysInActivityAndCanBeRetried() async throws {
        let fixture = try await fixture()
        await fixture.transport.setFailsPages(true)
        fixture.start()
        let ended = await waitUntil { !fixture.preload.isRunning }
        XCTAssertTrue(ended)

        XCTAssertEqual(fixture.preload.summary?.errors, 3)
        XCTAssertEqual(fixture.preload.outcome, "Failed")
        XCTAssertNotNil(fixture.saved, "The download continues when the account reopens")
        let entry = try XCTUnwrap(fixture.activity.attention.first)
        XCTAssertEqual(entry.kind, .thumbnailDownload)
        XCTAssertEqual(entry.failure?.message, "No thumbnails could be downloaded.")

        await fixture.transport.setFailsPages(false)
        fixture.activity.retry(entry.id)
        XCTAssertTrue(fixture.preload.isRunning)
        let retried = await waitUntil { !fixture.preload.isRunning }
        XCTAssertTrue(retried)
        XCTAssertEqual(fixture.preload.summary?.fetched, 3)
        XCTAssertEqual(fixture.preload.outcome, "Done")
        XCTAssertTrue(fixture.activity.entries.isEmpty)
        XCTAssertNil(fixture.saved)
    }

    func testPartlyFailedDownloadSaysHowManyFailed() async throws {
        let fixture = try await fixture()
        await fixture.transport.setFailingThumbnails([2])
        fixture.start()
        let ended = await waitUntil { !fixture.preload.isRunning }
        XCTAssertTrue(ended)

        XCTAssertEqual(fixture.preload.outcome, "Partly failed")
        let entry = try XCTUnwrap(fixture.activity.attention.first)
        XCTAssertEqual(entry.failure?.message, "1 of 3 thumbnails could not be downloaded.")
        XCTAssertNotNil(entry.retry)
        XCTAssertNotNil(fixture.saved)

        // The same thumbnail fails again: it is still reported, but not tried at every launch.
        fixture.activity.retry(entry.id)
        let retried = await waitUntil { !fixture.preload.isRunning }
        XCTAssertTrue(retried)
        XCTAssertEqual(fixture.preload.summary?.reused, 2)
        XCTAssertEqual(fixture.activity.attention.count, 1)
        XCTAssertNotNil(fixture.activity.attention.first?.retry)
        XCTAssertNil(fixture.saved)
    }

    func testQualityChangeContinuesTheDownloadAtTheNewQuality() async throws {
        let fixture = try await fixture(PreloadTransport(released: [.xl]))
        fixture.start()
        let requested = await waitUntil { await !fixture.transport.requestedSizes.isEmpty }
        XCTAssertTrue(requested)

        fixture.preferences.thumbnailSize = .xl
        await fixture.transport.gate.release(.m)
        let ended = await waitUntil { fixture.saved == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(fixture.preload.outcome, "Done")
        let large = try await fixture.cachedCount(.xl)
        XCTAssertEqual(large, 3)
    }

    /// The saved request outlives a quality change made while another account was open.
    func testResumedDownloadUsesTheCurrentQuality() async throws {
        let fixture = try await fixture(PreloadTransport(released: [.xl]))
        fixture.start()
        fixture.preload.suspend()
        let suspended = await waitUntil { !fixture.preload.isRunning }
        XCTAssertTrue(suspended)
        XCTAssertNotNil(fixture.saved)

        fixture.preferences.thumbnailSize = .xl
        fixture.preload.resumeIfRequested(library: fixture.library)
        let ended = await waitUntil { fixture.saved == nil }
        XCTAssertTrue(ended)
        let large = try await fixture.cachedCount(.xl)
        XCTAssertEqual(large, 3)
    }

    func testQualityChangeThatFreesRoomContinuesAPausedDownload() async throws {
        let fixture = try await fixture(budget: 10_000_000)
        let medium = ThumbnailCacheIdentity(key: "stored", family: "stored", size: .m)
        try await fixture.repository.store.put(medium.key, kind: .thumbnail, data: Data(count: 9_000_000),
                                               validatedRun: nil, thumbnail: medium)
        fixture.start()
        let paused = await waitUntil { fixture.preload.pausedForSpace }
        XCTAssertTrue(paused)

        fixture.preferences.thumbnailSize = .sm
        let ended = await waitUntil { fixture.saved == nil }
        XCTAssertTrue(ended)
        XCTAssertFalse(fixture.preload.pausedForSpace)
        let small = try await fixture.cachedCount(.sm)
        XCTAssertEqual(small, 3)
    }
}
