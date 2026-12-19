import Foundation
import GRDB
import SynologyAPI
import XCTest
@testable import PhotoCache

private actor EditableLibraryTransport: TestPhotosTransport {
    private var count = 1
    func setCount(_ value: Int) { count = value }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [.init(day: CaptureDay(year: 2024, month: 1, day: 1), count: count)],
                                 completeness: initial ? .partial : .complete)
    }
}

/// Holds the store right after it commits a collection catalog, until the test continues it.
private final class CatalogCommitPause: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var wrote = false
    private var paused = false
    private let continued = DispatchSemaphore(value: 0)
    var isPaused: Bool { lock.withLock { paused } }
    func resume() { continued.signal() }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        eventKind.tableName == CollectionStateRecord.databaseTableName
    }
    func databaseDidChange(with event: DatabaseEvent) { lock.withLock { wrote = true } }
    func databaseDidCommit(_ db: Database) {
        let first = lock.withLock { () -> Bool in
            guard wrote, !paused else { return false }
            paused = true
            return true
        }
        if first { _ = continued.wait(timeout: .now() + 5) }
    }
    func databaseDidRollback(_ db: Database) {}
}

/// Selections verify against the repository's current timeline, so a view must hear of every
/// change to it, also when another consumer's read causes the change.
final class UnpublishedTimelineTests: XCTestCase {
    private let collection = PhotoCollectionDescriptor.library(.personal)

    private func makeRepository(_ transport: EditableLibraryTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
    }

    func testTimelineStoredByASupersededJobReachesOpenViews() async throws {
        let root = temporaryTestRoot("superseded-timeline")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = EditableLibraryTransport()
        let repository = try makeRepository(transport, root: root)
        _ = try await repository.verifiedTimelineSnapshot(collection: collection)
        let refreshes = await repository.timelineRefreshes(collection: collection)

        // The catalog changes on the NAS, and the job that stores it is superseded after its commit.
        try await repository.refreshMetadata()
        await transport.setCount(2)
        let pause = CatalogCommitPause()
        await repository.store.database.add(transactionObserver: pause, extent: .observerLifetime)
        let superseded = Task { [collection] in for await _ in await repository.timeline(collection: collection) {} }
        let stored = await waitUntil { pause.isPaused }
        XCTAssertTrue(stored)
        superseded.cancel()
        let released = await waitUntil { [collection] in await repository.metadata.timelineJobs[collection] == nil }
        XCTAssertTrue(released)
        pause.resume()
        await superseded.value

        // Another consumer, such as the background sync, reads the stored catalog.
        let current = try await repository.verifiedTimelineSnapshot(collection: collection)
        XCTAssertEqual(current.sections.first?.list.first?.itemCount, 2)
        let published = await firstTimeline(refreshes)
        XCTAssertEqual(published?.sections, current.sections, "The open view still shows the timeline that selections no longer verify against")
        let latest = await repository.latestTimelineSnapshot(collection: collection)
        XCTAssertEqual(latest?.sections, current.sections)
    }

    /// A catalog evicted from the cache makes the next reader show a partial initial timeline,
    /// which must not replace the one that open views show.
    func testInitialTimelineOfAnotherReaderKeepsTheShownTimelineCurrent() async throws {
        let root = temporaryTestRoot("initial-timeline")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = EditableLibraryTransport()
        let repository = try makeRepository(transport, root: root)
        let shown = try await repository.verifiedTimelineSnapshot(collection: collection)
        _ = try await repository.store.database.write { try CollectionStateRecord.deleteAll($0) }
        await transport.setCount(2)

        for await event in await repository.timeline(collection: collection) {
            guard case .value(let value, verified: false) = event else { continue }
            XCTAssertEqual(value.sections.first?.list.first?.itemCount, 2)
            let latest = await repository.latestTimelineSnapshot(collection: collection)
            XCTAssertEqual(latest?.sections, shown.sections)
            break
        }
    }

    /// The first published timeline, or nil when none arrives.
    private func firstTimeline(_ stream: AsyncStream<ResourceEvent<TimelineSnapshot>>) async -> TimelineSnapshot? {
        await withTaskGroup(of: TimelineSnapshot?.self) { group in
            group.addTask {
                for await event in stream { if case .value(let snapshot, true) = event { return snapshot } }
                return nil
            }
            group.addTask {
                _ = await waitUntil(timeout: .seconds(1)) { Task.isCancelled }
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
