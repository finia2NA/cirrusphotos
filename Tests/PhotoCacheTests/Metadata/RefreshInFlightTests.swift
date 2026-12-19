import Foundation
import SynologyAPI
import XCTest
@testable import PhotoCache

/// Answers with what the NAS held when a request arrived, and holds the answers while blocked.
private actor InFlightTransport: TestPhotosTransport {
    private let gate = TestReleaseGate<String>()
    private var count = 1
    private(set) var catalogReads = 0
    private(set) var listReads = 0
    func setCount(_ value: Int) { count = value }
    func release() async { await gate.release("answers") }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        let catalog = try CollectionDayCatalog(days: [.init(day: CaptureDay(year: 2024, month: 1, day: 1), count: count)],
                                               completeness: initial ? .partial : .complete)
        if initial { return catalog }
        catalogReads += 1
        // A response that already left the NAS arrives even when its reader was cancelled.
        try? await gate.wait(for: "answers")
        return catalog
    }
    func albums() async throws -> [AlbumSummary] {
        let albums = [AlbumSummary(id: 1, name: "fixture", itemCount: count)]
        listReads += 1
        try? await gate.wait(for: "answers")
        return albums
    }
}

/// A request in flight when Refresh starts can carry an answer older than the NAS's current
/// state, so it must not count as validated after Refresh.
final class RefreshInFlightTests: XCTestCase {
    private func makeRepository(_ transport: InFlightTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
    }

    private static func verifiedCounts<Value: Sendable>(_ stream: AsyncStream<ResourceEvent<Value>>,
                                                        count: @Sendable (Value) -> Int?) async -> [Int?] {
        var counts: [Int?] = []
        for await event in stream {
            switch event {
            case .value(let value, true): counts.append(count(value))
            case .failure(let error): XCTFail(error.localizedDescription)
            default: break
            }
        }
        return counts
    }

    func testRefreshReplacesATimelineRequestInFlight() async throws {
        let root = temporaryTestRoot("timeline-refresh-in-flight")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = InFlightTransport()
        let repository = try makeRepository(transport, root: root)
        @Sendable func read() async -> [Int?] {
            await Self.verifiedCounts(repository.timeline(collection: .library(.personal))) { $0.sections.first?.list.first?.itemCount }
        }
        let open = Task { await read() }
        let started = await waitUntil { await transport.catalogReads == 1 }
        XCTAssertTrue(started)

        await transport.setCount(2)
        try await repository.refreshMetadata()
        await transport.release()

        let shown = await open.value
        XCTAssertEqual(shown, [2], "The open reader gets the timeline read after Refresh started")
        let later = await read()
        XCTAssertEqual(later, [2])
    }

    func testRefreshReplacesAnAlbumListRequestInFlight() async throws {
        let root = temporaryTestRoot("album-list-refresh-in-flight")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = InFlightTransport()
        let repository = try makeRepository(transport, root: root)
        @Sendable func read() async -> [Int?] {
            await Self.verifiedCounts(repository.albums()) { $0.first?.itemCount }
        }
        let open = Task { await read() }
        let started = await waitUntil { await transport.listReads == 1 }
        XCTAssertTrue(started)

        await transport.setCount(2)
        try await repository.refreshMetadata()
        await transport.release()

        let shown = await open.value
        XCTAssertEqual(shown, [2], "The open reader gets the list read after Refresh started")
        let later = await read()
        XCTAssertEqual(later, [2])
    }
}
