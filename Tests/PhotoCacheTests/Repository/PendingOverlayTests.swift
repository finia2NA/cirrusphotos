import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

final class PendingOverlayTests: XCTestCase {
    private let section = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
    private let identity = PhotoItemIdentity(scope: .space(.personal), itemID: 1)

    private func item(favorite: Bool = false) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":1,"filename":"1.jpg","time":1712102400,"type":"photo","additional":{"thumbnail":{"unit_id":1,"cache_key":"k","sm":"ready","m":"ready","xl":"ready"},"resolution":{"width":400,"height":300},"orientation":1,"favorite":\(favorite),"rating":0}}
        """.utf8))
    }

    private func repository(_ root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "pending", password: "pw"), budget: 100_000_000,
                                   cacheRoot: root, transport: PendingOverlayTransport())
    }

    private func shownItem(_ repository: CachedPhotosRepository,
                           collection: PhotoCollectionDescriptor = .library(.personal)) async -> PhotoItem? {
        var shown: PhotoItem?
        for await event in await repository.page(section, collection: collection, allowNetwork: false) {
            if case .value(let page, _) = event { shown = page.slots.first?.item }
        }
        return shown
    }

    func testNewSubscriberReceivesCurrentEntriesGroupedByScope() async throws {
        let root = temporaryTestRoot("PendingReplay")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try repository(root)
        await repository.setPending([
            identity: PendingItemFields(favorite: true),
            PhotoItemIdentity(scope: .album(9), itemID: 1): PendingItemFields(annotations: PhotoAnnotations(rating: 4, tags: [])),
        ])
        var changes = await repository.photoItemChanges().makeAsyncIterator()
        var replayed: [PhotoContentScope: PhotoItemChange] = [:]
        for _ in 0..<2 { if let change = await changes.next() { replayed[change.scope] = change } }
        XCTAssertEqual(replayed[.space(.personal)]?.favoriteValues, [1: true])
        XCTAssertEqual(replayed[.album(9)]?.annotations[1]?.rating, 4)
    }

    func testSettlingRemovesTheEntryAndAnnouncesTheAuthoritativeValue() async throws {
        let root = temporaryTestRoot("PendingSettle")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try repository(root)
        try await seedMetadataPage([try item()], section: section, repository: repository)
        var changes = await repository.photoItemChanges().makeAsyncIterator()
        await repository.setPending([identity: PendingItemFields(favorite: true, annotations: PhotoAnnotations(rating: 3, tags: []))])
        let expected = await changes.next()
        XCTAssertEqual(expected?.favoriteValues[1], true)
        let during = await shownItem(repository)
        XCTAssertEqual(during?.isFavorite, true)
        XCTAssertEqual(during?.rating, 3)

        await repository.settlePending([identity], field: .favorite,
                                       authoritative: [PhotoItemChange(items: [:], favoriteValues: [1: false], scope: .space(.personal))])
        let authoritative = await changes.next()
        XCTAssertEqual(authoritative?.favoriteValues[1], false)
        let afterFavorite = await shownItem(repository)
        XCTAssertEqual(afterFavorite?.isFavorite, false, "A settled field shows the stored value again")
        XCTAssertEqual(afterFavorite?.rating, 3, "Other expected fields stay until they settle")

        await repository.settlePending([identity], field: .annotations, authoritative: [])
        let afterAll = await shownItem(repository)
        XCTAssertEqual(afterAll?.rating, 0)
        let remaining = await repository.photoItemChanges()
        let replay = Task { var iterator = remaining.makeAsyncIterator(); return await iterator.next() }
        try await Task.sleep(for: .milliseconds(50))
        replay.cancel()
        let replayed = await replay.value
        XCTAssertNil(replayed, "Nothing is pending after both fields settled")
    }

    func testEntriesApplyOnlyToTheirScope() async throws {
        let root = temporaryTestRoot("PendingScope")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try repository(root)
        try await seedMetadataPage([try item()], section: section, repository: repository)
        try await seedMetadataPage([try item()], section: section, repository: repository, collection: .library(.shared))
        await repository.setPending([identity: PendingItemFields(favorite: true)])
        let personal = await shownItem(repository)
        let shared = await shownItem(repository, collection: .library(.shared))
        XCTAssertEqual(personal?.isFavorite, true)
        XCTAssertEqual(shared?.isFavorite, false)
    }

    func testNothingIsWrittenToTheStore() async throws {
        let root = temporaryTestRoot("PendingStore")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try repository(root)
        try await seedMetadataPage([try item()], section: section, repository: repository)
        await repository.setPending([identity: PendingItemFields(favorite: true, annotations: PhotoAnnotations(rating: 5, tags: []),
                                                                 rotated: try item().rotated(.clockwise))])
        let shown = await shownItem(repository)
        XCTAssertEqual(shown?.isFavorite, true)
        XCTAssertEqual(shown?.pendingRotationQuarterTurns, 1)
        let store = await repository.store
        let namespace = await repository.personalMetadataNamespace
        let stored = try await store.metadataDetails(namespace, ids: [1], currentRun: repository.runID)[1]?.item
        XCTAssertEqual(stored?.isFavorite, false)
        XCTAssertEqual(stored?.rating, 0)
        XCTAssertEqual(stored?.additional?.resolution?.width, 400)
    }
}

private actor PendingOverlayTransport: TestPhotosTransport {}
