import Foundation
import Observation
import PhotoCache
import SynologyAPI
import XCTest
@testable import CirrusPhotosApp

/// One day with a stack (A.JPG and A.ARW) and two photos outside stacks. Rating writes wait
/// until they are released.
private actor RatingTransport: TestPhotosTransport {
    static let section = TimelineSection(offset: 0, limit: 4, list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 4)])
    struct Write: Equatable { let ids: [Int64]; let rating: Int }

    private var names: [(id: Int64, name: String)] = [(1, "A.JPG"), (2, "A.ARW"), (3, "B.JPG"), (4, "C.JPG")]
    private var ratings: [Int64: Int] = [:]
    private let writes = TestReleaseGate<String>()
    private(set) var writeCalls: [Write] = []

    func releaseWrites() async { await writes.release("write") }
    /// Another client deletes B.JPG, so C.JPG takes its position.
    func deleteSecondPhoto() { names.removeAll { $0.id == 3 } }

    func photos() throws -> [PhotoItem] {
        try names.map { entry in
            try JSONDecoder().decode(PhotoItem.self, from: Data("""
            {"id":\(entry.id),"filename":"\(entry.name)","time":1713571200,"type":"photo","folder_id":10,
             "additional":{"thumbnail":{"unit_id":\(entry.id),"cache_key":"k\(entry.id)","m":"ready","xl":"ready"},
                           "resolution":{"width":30,"height":20},"rating":\(ratings[entry.id] ?? 0)}}
            """.utf8))
        }
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        let section = TimelineSection(offset: 0, limit: names.count,
                                      list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: names.count)])
        return try fixtureDayCatalog(TimelineSnapshot(sections: collection == .library(.personal) ? [section] : []), initial: initial)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        try fixtureBatch(Array(photos().dropFirst(request.offset).prefix(request.limit)), request: request, fields: fields)
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { try photos().filter { ids.contains($0.id) } }
    func setRating(itemIDs: [Int64], rating: Int, space: PhotoSpace) async throws {
        writeCalls.append(Write(ids: itemIDs, rating: rating))
        try await writes.wait(for: "write")
        for id in itemIDs { ratings[id] = rating }
    }
    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, space: PhotoSpace) async throws -> Data { Data([1]) }
    func fullImage(_ resource: FullImageResource, etag: String?, lastModified: String?) async throws -> MediaResponse {
        MediaResponse(data: Data([2]), etag: nil, lastModified: nil)
    }
}

/// A rating key whose menu command is disabled makes AppKit play the alert sound and is lost.
@MainActor
final class RatingCommandTests: XCTestCase {
    private let library = PhotoCollectionDescriptor.library(.personal)

    private func makeModel(_ name: String) async throws -> (LibraryModel, RatingTransport, URL) {
        let root = temporaryTestRoot(name)
        let transport = RatingTransport()
        let repository = try CachedPhotosRepository(credentials: .init(username: name, password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let model = LibraryModel(repository: repository)
        await model.load()
        for await _ in await repository.page(RatingTransport.section, collection: library) {}
        return (model, transport, root)
    }

    /// Publishes the browser's selection of one photo, as the browser does after a click or arrow key.
    private func select(_ ordinal: Int, id: Int64, in collection: PhotoCollectionDescriptor, owner: UUID = UUID(), model: LibraryModel) {
        let timeline = model.snapshot(for: collection)
        model.installBrowserCommands(snapshot: BrowserCommandSnapshot(
            owner: owner, active: true, canOpen: true, canToggleFavorite: true, collection: collection,
            indexFingerprint: timeline?.fingerprint, selectionGeneration: "gen:0", selectedOrdinals: IndexSet(integer: ordinal),
            knownItemIDsByOrdinal: [ordinal: id], timeline: timeline, authority: model.selectionAuthority(for: collection)), handler: nil)
    }

    private func waitForWrites(_ expected: [RatingTransport.Write], _ transport: RatingTransport,
                               file: StaticString = #filePath, line: UInt = #line) async {
        _ = await waitUntil { await transport.writeCalls.count >= expected.count }
        let calls = await transport.writeCalls
        XCTAssertEqual(calls, expected, file: file, line: line)
    }

    private func viewer(_ model: LibraryModel, _ transport: RatingTransport) async throws -> PhotoViewerPresentation {
        let repository = try XCTUnwrap(model.repository), snapshot = try XCTUnwrap(model.snapshot(for: library))
        let photos = try await transport.photos()
        return PhotoViewerPresentation(repository: repository, collection: library, index: LibraryIndex(snapshot: snapshot),
            request: PhotoViewerOpenRequest(seed: PhotoViewerSeed(sectionIndex: 0, pageOffset: 0, item: photos[0],
                                                                 page: photos, pageVerified: true), source: PhotoViewerSourceAnchor()),
            thumbnailSize: .m, allowNetwork: true, snapshotRevision: 1)
    }

    func testRatingTheNextPhotosDuringAWriteReachesEachOne() async throws {
        let (model, transport, root) = try await makeModel("RatingQueue")
        defer { try? FileManager.default.removeItem(at: root) }
        select(0, id: 1, in: library, model: model)
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [1], rating: 3)], transport)

        select(2, id: 3, in: library, model: model)
        XCTAssertTrue(model.canAnnotate, "the rating command stays enabled while another photo's rating is written")
        model.setSelectionRating(4)
        // The selection has moved on when the second rating is sent.
        select(3, id: 4, in: library, model: model)
        await transport.releaseWrites()
        await waitForWrites([.init(ids: [1], rating: 3), .init(ids: [3], rating: 4)], transport)
    }

    func testRatingAnUnstackedPhotoInAStackedViewDuringAWrite() async throws {
        let (model, transport, root) = try await makeModel("RatingStacked")
        defer { try? FileManager.default.removeItem(at: root) }
        let filter = LibraryFilterModel()
        filter.configure(library: model, source: library)
        filter.setStacking(StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .processed))
        let stacked = await waitUntil { filter.activeCollection != nil }
        XCTAssertTrue(stacked)
        let collection = try XCTUnwrap(filter.activeCollection)
        XCTAssertEqual(model.filterMembership(for: collection), [[1, 3, 4]])

        select(0, id: 1, in: collection, model: model)
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [1, 2], rating: 3)], transport)
        select(1, id: 3, in: collection, model: model)
        XCTAssertTrue(model.canAnnotate)
        model.setSelectionRating(5)
        await transport.releaseWrites()
        await waitForWrites([.init(ids: [1, 2], rating: 3), .init(ids: [3], rating: 5)], transport)
        await filter.end()
    }

    /// Each press sees the result of the one before it, so the second press of a rating clears it.
    func testPressingARatingAgainDuringItsWriteClearsIt() async throws {
        let (model, transport, root) = try await makeModel("RatingTwice")
        defer { try? FileManager.default.removeItem(at: root) }
        select(2, id: 3, in: library, model: model)
        model.setSelectionRating(3)
        model.setSelectionRating(3)
        await transport.releaseWrites()
        await waitForWrites([.init(ids: [3], rating: 3), .init(ids: [3], rating: 0)], transport)
    }

    func testWaitingRatingIsRefusedWhenItsPhotoWasReplaced() async throws {
        let (model, transport, root) = try await makeModel("RatingReplaced")
        defer { try? FileManager.default.removeItem(at: root) }
        select(0, id: 1, in: library, model: model)
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [1], rating: 3)], transport)
        select(2, id: 3, in: library, model: model)
        model.setSelectionRating(4)

        await transport.deleteSecondPhoto()
        await model.refresh()
        let changed = await waitUntil { model.snapshot(for: .library(.personal))?.sections.first?.list.first?.itemCount == 3 }
        XCTAssertTrue(changed)
        await transport.releaseWrites()
        let reported = await waitUntil { !model.activity.attention.isEmpty }
        XCTAssertTrue(reported, "a rating that cannot be sent is reported, not dropped")
        await waitForWrites([.init(ids: [1], rating: 3)], transport)
    }

    func testViewerRatingsDuringAWriteStayWithTheirPhotos() async throws {
        let (model, transport, root) = try await makeModel("RatingViewer")
        defer { try? FileManager.default.removeItem(at: root) }
        let viewer = try await viewer(model, transport)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [1], rating: 3)], transport)
        // Pressed again and then navigated away: this press clears the first photo's rating.
        model.setSelectionRating(3)
        for (id, rating) in [(Int64(2), 4), (3, 5)] {
            viewer.navigateNext()
            let shown = await waitUntil { viewer.state?.item?.id == id }
            XCTAssertTrue(shown)
            XCTAssertTrue(model.canAnnotate)
            model.setSelectionRating(rating)
        }
        viewer.navigateNext()
        let moved = await waitUntil { viewer.state?.item?.id == 4 }
        XCTAssertTrue(moved)

        await transport.releaseWrites()
        await waitForWrites([.init(ids: [1], rating: 3), .init(ids: [1], rating: 0),
                             .init(ids: [2], rating: 4), .init(ids: [3], rating: 5)], transport)
        model.setActiveViewer(nil)
        XCTAssertTrue(viewer.close())
        await viewer.session.close()
    }

    /// A changed timeline replaces a stacked view's collection. Menus read the commands after the old
    /// collection went and before the new browser publishes its selection, so that must notify them.
    func testCommandsNoticeTheBrowserOfAReplacedStackedView() {
        let model = LibraryModel()
        let old = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        let new = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        let snapshot = TimelineSnapshot(sections: [RatingTransport.section])
        model.registerSessionCollection(old, snapshot: snapshot, source: library)
        select(1, id: 3, in: old, model: model)
        XCTAssertTrue(model.canAnnotate)

        model.unregisterSessionCollection(old)
        model.registerSessionCollection(new, snapshot: snapshot, source: library)
        final class Notices: @unchecked Sendable { var names: Set<String> = [] }
        let notices = Notices()
        func observe(_ name: String, _ read: () -> Bool) {
            withObservationTracking { XCTAssertFalse(read(), name) } onChange: { notices.names.insert(name) }
        }
        observe("rate") { model.canAnnotate }
        observe("rotate") { model.canRotate }
        observe("delete") { model.canDeleteSelection }
        observe("album") { model.canManageAlbumSelection }
        select(1, id: 3, in: new, model: model)
        XCTAssertTrue(model.canAnnotate)
        XCTAssertEqual(notices.names, ["rate", "rotate", "delete", "album"])
    }
}
