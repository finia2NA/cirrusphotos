import Foundation
import GRDB
import PhotoCache
import SynologyAPI
import XCTest
@testable import CirrusPhotosApp

private actor StaleSelectionTransport: TestPhotosTransport {
    static let day = TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)
    private var favoritesFailing = false
    private(set) var failedFavoriteReads = 0
    func setFavoritesFailing(_ failing: Bool) { favoritesFailing = failing }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        if favoritesFailing, collection == .favorites(.personal) {
            failedFavoriteReads += 1
            throw SynologyAPIError.transport("offline")
        }
        return try fixtureDayCatalog(TimelineSnapshot(sections: [.init(offset: 0, limit: 1, list: [Self.day])]), initial: initial)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        try fixtureBatch([Self.item], request: request, fields: fields)
    }
    func setFavorite(itemIDs: [Int64], favorite: Bool, space: PhotoSpace) async throws {}

    static var item: PhotoItem {
        get throws {
            try JSONDecoder().decode(PhotoItem.self, from: Data("""
            {"id":1,"filename":"IMG_1.jpg","time":1712102400,"type":"photo","additional":{"favorite":true}}
            """.utf8))
        }
    }
}

/// The selection the browser captures from what `LibraryModel` shows must verify again once
/// the repository settled, without the user reloading the collection.
@MainActor
final class StaleSelectionAppTests: XCTestCase {
    private func loadedModel(_ transport: StaleSelectionTransport, root: URL) async throws -> (LibraryModel, CachedPhotosRepository) {
        let repository = try CachedPhotosRepository(credentials: .init(username: "alice", password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let model = LibraryModel(repository: repository)
        await model.load()
        return (model, repository)
    }

    /// Resolves the first photo of `collection` as a browser command would.
    private func resolveFirst(_ collection: PhotoCollectionDescriptor, model: LibraryModel,
                              repository: CachedPhotosRepository) async -> [Int64]? {
        guard let timeline = model.snapshot(for: collection), let authority = model.selectionAuthority(for: collection) else { return nil }
        let selection = PhotoSelectionSnapshot(collection: collection, timeline: timeline, timelineFingerprint: timeline.fingerprint,
                                               selectedOrdinals: IndexSet(integer: 0), knownItemIDsByOrdinal: [0: 1], authority: authority)
        return await SelectionItemResolver(repository: repository).resolve(selection)?.map(\.id)
    }

    func testSelectionsWorkAfterAMetadataClearFails() async throws {
        let root = temporaryTestRoot("StaleSelectionReset")
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, repository) = try await loadedModel(StaleSelectionTransport(), root: root)
        let before = await resolveFirst(.library(.personal), model: model, repository: repository)
        XCTAssertEqual(before, [1])
        // A cached row that cannot be deleted fails the whole clear.
        let database = try DatabaseQueue(path: root.appendingPathComponent("index.sqlite").path)
        try await database.write { db in
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE '%collection_state%'") {
                try db.execute(sql: "CREATE TRIGGER refuse_clear BEFORE DELETE ON \(table) BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
        }

        await model.clearMetadataCache()

        XCTAssertNotNil(model.cacheResetError)
        let resolved = await waitUntil { await self.resolveFirst(.library(.personal), model: model, repository: repository) == [1] }
        XCTAssertTrue(resolved, "Selections of the shown library stay refused after a failed clear")
    }

    func testFavoritesSelectionsWorkAfterTheirRefreshFailed() async throws {
        let root = temporaryTestRoot("StaleSelectionFavorites")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = StaleSelectionTransport()
        let (model, repository) = try await loadedModel(transport, root: root)
        let before = await resolveFirst(.favorites(.personal), model: model, repository: repository)
        XCTAssertEqual(before, [1])

        await transport.setFavoritesFailing(true)
        let item = try StaleSelectionTransport.item
        try await repository.setFavoritesBatch(action: SelectionFavoriteAction(
            affectedIDs: [1], targetFavorite: true, sectionsByID: [1: .init(offset: 0, limit: 1, list: [StaleSelectionTransport.day])],
            collection: .library(.personal), itemsByID: [1: item]))
        let failed = await waitUntil { model.error(for: .favorites(.personal)) != nil }
        XCTAssertTrue(failed)
        let offline = await resolveFirst(.favorites(.personal), model: model, repository: repository)
        XCTAssertNil(offline, "The written day is not proven while the NAS cannot be read")

        await transport.setFavoritesFailing(false)
        let resolved = await waitUntil { await self.resolveFirst(.favorites(.personal), model: model, repository: repository) == [1] }
        XCTAssertTrue(resolved, "Favorites selections stay refused until the timeline reloads")
    }
}
