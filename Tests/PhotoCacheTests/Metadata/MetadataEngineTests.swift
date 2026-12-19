import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

private actor EngineTransport: TestPhotosTransport {
    var versionCalls = 0
    var changeCalls = 0
    var mode: Mode
    enum Mode: Sendable { case empty, deletions, partial, tooLarge, rejected, unsupported, offline }
    init(_ mode: Mode) { self.mode = mode }
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor {
        versionCalls += 1
        return DiffCursor(diffVersion: 100, versionTime: 100)
    }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        changeCalls += 1
        switch mode {
        case .empty: return PhotoDiff(cursor: .init(diffVersion: 2, versionTime: 2), modifiedItemIDs: [], deletedItemIDs: [])
        case .deletions: return PhotoDiff(cursor: .init(diffVersion: 2, versionTime: 2), modifiedItemIDs: [],
                                          deletedItemIDs: cursor.diffVersion == 1 ? Array(1...9_370) : [], similarGroupCount: 58)
        case .partial: return PhotoDiff(cursor: .init(diffVersion: 2, versionTime: 2), modifiedItemIDs: [], deletedItemIDs: [], hasNext: true)
        case .tooLarge: throw SynologyAPIError.responseTooLarge(4 * 1024 * 1024)
        case .rejected: throw SynologyAPIError.api(700)
        case .unsupported: throw SynologyAPIError.api(103)
        case .offline: throw SynologyAPIError.transport("fixture offline")
        }
    }
    func counts() -> (Int, Int) { (versionCalls, changeCalls) }
}
private actor FavoriteEventTransport: TestPhotosTransport {
    let unsupported: Bool
    init(unsupported: Bool) { self.unsupported = unsupported }
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { DiffCursor(diffVersion: 100, versionTime: 100) }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        PhotoDiff(cursor: .init(diffVersion: 2, versionTime: 2), modifiedItemIDs: [], deletedItemIDs: [])
    }
    func userEvents(since cursor: DiffCursor) async throws -> UserEventDiff {
        guard cursor.diffVersion == 1 else { return UserEventDiff(cursor: .init(diffVersion: 2, versionTime: 2), favorites: []) }
        return UserEventDiff(cursor: .init(diffVersion: 2, versionTime: 2), favorites: [.init(itemIDs: [5], favorite: true)],
                             hasUnsupportedActivity: unsupported)
    }
}
/// Runs a local cache write while the first `writes` change reads are under way.
private actor LocalWriteTransport: TestPhotosTransport {
    private var writes: Int
    private var write: (@Sendable () async throws -> Void)?
    private(set) var reads = 0
    init(writes: Int) { self.writes = writes }
    func onRead(_ write: @escaping @Sendable () async throws -> Void) { self.write = write }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        reads += 1
        if writes > 0 {
            writes -= 1
            try await write?()
        }
        return PhotoDiff(cursor: .init(diffVersion: 2, versionTime: 2), modifiedItemIDs: [], deletedItemIDs: [])
    }
}
/// The favorite feed as observed on the NAS: favorites, then other changes. The first page
/// stops at the last favorite change with `has_next` and a cursor whose time is out of order.
private actor PagedFavoriteEventTransport: TestPhotosTransport {
    enum Ending: Sendable { case reachesEnd, stalls, neverEnds }
    let ending: Ending
    var eventReads: [DiffCursor] = []
    init(_ ending: Ending) { self.ending = ending }
    static let end = DiffCursor(diffVersion: 3, versionTime: 3)
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { DiffCursor(diffVersion: 100, versionTime: 100) }
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff {
        PhotoDiff(cursor: Self.end, modifiedItemIDs: [], deletedItemIDs: [])
    }
    func userEvents(since cursor: DiffCursor) async throws -> UserEventDiff {
        eventReads.append(cursor)
        if cursor == Self.end { return UserEventDiff(cursor: Self.end, favorites: []) }
        if cursor.diffVersion == 1 {
            return UserEventDiff(cursor: .init(diffVersion: 2, versionTime: 9_000), favorites: [.init(itemIDs: [5, 6], favorite: true)],
                                 hasNext: true)
        }
        switch ending {
        case .reachesEnd: return UserEventDiff(cursor: Self.end, favorites: [])
        case .stalls: return UserEventDiff(cursor: cursor, favorites: [], hasNext: true)
        case .neverEnds: return UserEventDiff(cursor: .init(diffVersion: cursor.diffVersion + 1, versionTime: 2), favorites: [], hasNext: true)
        }
    }
    func reads() -> [DiffCursor] { eventReads }
}
final class MetadataEngineTests: XCTestCase, @unchecked Sendable {
    private func repository(_ transport: EngineTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root, transport: transport)
    }
    private func seedCheckpoint(_ repository: CachedPhotosRepository) async throws -> MetadataStoreVersion {
        try await repository.initializeMetadataEngine()
        let namespace = await repository.personalMetadataNamespace
        let store = await repository.store
        try await store.applyMetadataChanges(namespace: namespace, cursor: .init(diffVersion: 1, versionTime: 1), replacements: [], deletedIDs: [], affectedDays: [], invalidateAll: true, currentRun: "prior", admission: store.metadataAdmission(namespace))
        return try await store.metadataState(namespace)
    }
    func testOneSourceCheckServesAllConcurrentDemands() async throws {
        let root = temporaryTestRoot("engine-shared")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = EngineTransport(.empty)
        let repository = try repository(transport, root: root)
        _ = try await seedCheckpoint(repository)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try await repository.reconcileMetadataSource() } }
            try await group.waitForAll()
        }
        let counts = await transport.counts()
        XCTAssertEqual(counts.0, 0); XCTAssertEqual(counts.1, 1)
        let state = try await repository.store.metadataState(repository.personalMetadataNamespace)
        XCTAssertEqual(state.cursor, .init(diffVersion: 2, versionTime: 2))
        let run = await repository.runID
        XCTAssertEqual(state.proofRun, run, "An empty terminal interval proves cached content")
    }
    /// Refresh reported "A newer metadata value replaced this request." when a rating or a page
    /// read changed the cache while it read the feed.
    func testALocalWriteDuringTheFeedReadIsFollowedByAnotherRead() async throws {
        for (writes, succeeds) in [(1, true), (100, false)] {
            let root = temporaryTestRoot("engine-local-write")
            defer { try? FileManager.default.removeItem(at: root) }
            let transport = LocalWriteTransport(writes: writes)
            let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root,
                                                        transport: transport)
            let old = try await seedCheckpoint(repository)
            let store = await repository.store, namespace = await repository.personalMetadataNamespace
            await transport.onRead {
                try await store.applyMetadataFavoriteValues([5: true], namespace: namespace, admission: store.metadataAdmission(namespace))
            }
            let result: Result<Void, any Error>
            do { result = .success(try await repository.reconcileMetadataSource(force: true)) } catch { result = .failure(error) }
            let state = try await store.metadataState(namespace), reads = await transport.reads
            XCTAssertEqual(state.resetEpoch, old.resetEpoch)
            if succeeds {
                XCTAssertNoThrow(try result.get())
                XCTAssertEqual(reads, 2)
                XCTAssertEqual(state.cursor, .init(diffVersion: 2, versionTime: 2))
            } else {
                XCTAssertThrowsError(try result.get())
                XCTAssertEqual(reads, 4, "The reads are bounded")
                XCTAssertEqual(state.cursor, old.cursor)
            }
        }
    }
    func testManyDeletionsAndSimilarGroupsApplyWithoutAReset() async throws {
        let root = temporaryTestRoot("engine-deletions")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try repository(EngineTransport(.deletions), root: root)
        let old = try await seedCheckpoint(repository)
        try await repository.reconcileMetadataSource()
        let state = try await repository.store.metadataState(repository.personalMetadataNamespace)
        XCTAssertEqual(state.resetEpoch, old.resetEpoch)
        XCTAssertEqual(state.cursor, .init(diffVersion: 2, versionTime: 2))
        let run = await repository.runID
        XCTAssertEqual(state.proofRun, run)
    }
    func testFavoriteEventsAdvanceTheCursorWithProofAndUnknownEventsRecover() async throws {
        for unsupported in [false, true] {
            let root = temporaryTestRoot("engine-favorite-events")
            defer { try? FileManager.default.removeItem(at: root) }
            let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root,
                                                        transport: FavoriteEventTransport(unsupported: unsupported))
            let old = try await seedCheckpoint(repository)
            try await repository.reconcileMetadataSource()
            let state = try await repository.store.metadataState(repository.personalMetadataNamespace)
            if unsupported {
                XCTAssertEqual(state.resetEpoch, old.resetEpoch + 1); XCTAssertNil(state.proofRun)
            } else {
                XCTAssertEqual(state.resetEpoch, old.resetEpoch)
                XCTAssertEqual(state.cursor, .init(diffVersion: 2, versionTime: 2))
                let run = await repository.runID
                XCTAssertEqual(state.proofRun, run)
                XCTAssertEqual(state.revision, old.revision + 1, "Favorite changes supersede in-flight writes")
            }
        }
    }
    func testFavoriteFeedIsFollowedToItsEndInsteadOfResetting() async throws {
        let root = temporaryTestRoot("engine-favorite-pages")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = PagedFavoriteEventTransport(.reachesEnd)
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root,
                                                    transport: transport)
        let old = try await seedCheckpoint(repository)
        try await repository.reconcileMetadataSource()
        let state = try await repository.store.metadataState(repository.personalMetadataNamespace)
        XCTAssertEqual(state.resetEpoch, old.resetEpoch, "A followed feed applies without a reset")
        XCTAssertEqual(state.cursor, PagedFavoriteEventTransport.end)
        let run = await repository.runID
        XCTAssertEqual(state.proofRun, run)
        let reads = await transport.reads()
        XCTAssertEqual(reads, [.init(diffVersion: 1, versionTime: 1), .init(diffVersion: 2, versionTime: 9_000), PagedFavoriteEventTransport.end],
                       "Two pages from the stored cursor, then the fence from the item feed's cursor")
    }
    func testFavoriteFeedThatStallsOrNeverEndsRecovers() async throws {
        for ending in [PagedFavoriteEventTransport.Ending.stalls, .neverEnds] {
            let root = temporaryTestRoot("engine-favorite-pages-recover")
            defer { try? FileManager.default.removeItem(at: root) }
            let transport = PagedFavoriteEventTransport(ending)
            let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "fixture"), cacheRoot: root,
                                                        transport: transport)
            let old = try await seedCheckpoint(repository)
            try await repository.reconcileMetadataSource()
            let state = try await repository.store.metadataState(repository.personalMetadataNamespace)
            XCTAssertEqual(state.resetEpoch, old.resetEpoch + 1, "\(ending)")
            let reads = await transport.reads().count
            XCTAssertEqual(reads, ending == .stalls ? 2 : CachedPhotosRepository.favoriteEventPageLimit, "\(ending)")
        }
    }
    func testRejectedPartialOversizedIntervalsRecoverOnceAndUnsupportedInvalidatesWithoutProof() async throws {
        for mode in [EngineTransport.Mode.partial, .tooLarge, .rejected, .unsupported] {
            let root = temporaryTestRoot("engine-repair")
            defer { try? FileManager.default.removeItem(at: root) }
            let transport = EngineTransport(mode)
            let repository = try repository(transport, root: root)
            let old = try await seedCheckpoint(repository)
            try await repository.reconcileMetadataSource()
            let state = try await repository.store.metadataState(repository.personalMetadataNamespace)
            XCTAssertEqual(state.resetEpoch, old.resetEpoch + 1)
            XCTAssertFalse(state.inventoryComplete)
            let counts = await transport.counts()
            XCTAssertEqual(counts.1, 1)
            switch mode {
            case .unsupported: XCTAssertNil(state.cursor); XCTAssertEqual(counts.0, 0)
            default: XCTAssertEqual(state.cursor, .init(diffVersion: 100, versionTime: 100)); XCTAssertEqual(counts.0, 1)
            }
        }
    }
    func testOfflineRetainsCheckpointWithoutRepairLoop() async throws {
        let root = temporaryTestRoot("engine-offline")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = EngineTransport(.offline)
        let repository = try repository(transport, root: root)
        let old = try await seedCheckpoint(repository)
        do { try await repository.reconcileMetadataSource(); XCTFail("Offline succeeded") } catch { }
        let current = try await repository.store.metadataState(repository.personalMetadataNamespace)
        XCTAssertEqual(current, old)
        let counts = await transport.counts()
        XCTAssertEqual(counts.0, 0); XCTAssertEqual(counts.1, 1)
    }
}
