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
    /// An older day with D.JPG whose page is read only once it is released.
    private let withheldDay: Bool
    private let withheldPage = TestReleaseGate<String>()
    private static let olderDay = TimelineDay(year: 2024, month: 4, day: 19, itemCount: 1)

    init(withheldDay: Bool = false) { self.withheldDay = withheldDay }
    func releaseWithheldDay() async { await withheldPage.release("page") }

    func releaseWrites() async { await writes.release("write") }
    /// Another client deletes B.JPG, so C.JPG takes its position.
    func deleteSecondPhoto() { names.removeAll { $0.id == 3 } }

    func photos() throws -> [PhotoItem] {
        try names.map { try photo($0.id, name: $0.name, time: 1_713_571_200) }
    }
    private func photo(_ id: Int64, name: String, time: Int64) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(name)","time":\(time),"type":"photo","folder_id":10,
         "additional":{"thumbnail":{"unit_id":\(id),"cache_key":"k\(id)","m":"ready","xl":"ready"},
                       "resolution":{"width":30,"height":20},"rating":\(ratings[id] ?? 0)}}
        """.utf8))
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        let section = TimelineSection(offset: 0, limit: names.count,
                                      list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: names.count)])
        let older = withheldDay ? [TimelineSection(offset: 0, limit: 1, list: [Self.olderDay])] : []
        return try fixtureDayCatalog(TimelineSnapshot(sections: collection == .library(.personal) ? [section] + older : []), initial: initial)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        if withheldDay, request.newestDay.day == Self.olderDay.day {
            try await withheldPage.wait(for: "page")
            return try fixtureBatch([photo(5, name: "D.JPG", time: 1_713_484_800)], request: request, fields: fields)
        }
        return try fixtureBatch(Array(photos().dropFirst(request.offset).prefix(request.limit)), request: request, fields: fields)
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        try (photos() + [photo(5, name: "D.JPG", time: 1_713_484_800)]).filter { ids.contains($0.id) }
    }
    func setRating(itemIDs: [Int64], rating: Int, space: PhotoSpace) async throws {
        writeCalls.append(Write(ids: itemIDs, rating: rating))
        try await writes.wait(for: "write")
        for id in itemIDs { ratings[id] = rating }
    }
    private(set) var favoriteCalls: [[Int64]] = []
    func setFavorite(itemIDs: [Int64], favorite: Bool, space: PhotoSpace) async throws { favoriteCalls.append(itemIDs) }
    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, space: PhotoSpace) async throws -> Data { Data([1]) }
    func fullImage(_ resource: FullImageResource, etag: String?, lastModified: String?) async throws -> MediaResponse {
        MediaResponse(data: Data([2]), etag: nil, lastModified: nil)
    }
}

/// A rating key whose menu command is disabled makes AppKit play the alert sound and is lost.
@MainActor
final class RatingCommandTests: XCTestCase {
    private let library = PhotoCollectionDescriptor.library(.personal)

    private func makeModel(_ name: String, transport: RatingTransport = RatingTransport()) async throws -> (LibraryModel, RatingTransport, URL) {
        let root = temporaryTestRoot(name)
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

    private func viewer(_ model: LibraryModel, _ transport: RatingTransport,
                        in collection: PhotoCollectionDescriptor? = nil) async throws -> PhotoViewerPresentation {
        let collection = collection ?? library
        let repository = try XCTUnwrap(model.repository), snapshot = try XCTUnwrap(model.snapshot(for: collection))
        let shown = model.filterMembership(for: collection)?.first
        let photos = try await transport.photos().filter { shown?.contains($0.id) ?? true }
        return PhotoViewerPresentation(repository: repository, collection: collection, index: LibraryIndex(snapshot: snapshot),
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

    /// The viewer shows the next photo a moment after the key; a command pressed in between is for that photo.
    func testViewerCommandsRightAfterMovingApplyToTheNextPhoto() async throws {
        let (model, transport, root) = try await makeModel("RatingAfterMove")
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let viewer = try await viewer(model, transport)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)

        model.setSelectionRating(2)
        viewer.navigateNext()
        model.setSelectionRating(4)
        model.toggleViewerFavorite()
        viewer.navigateNext()
        viewer.navigateNext()
        model.setSelectionRating(5)

        await waitForWrites([.init(ids: [1], rating: 2), .init(ids: [2], rating: 4), .init(ids: [4], rating: 5)], transport)
        let favorited = await waitUntil { await transport.favoriteCalls == [[2]] }
        XCTAssertTrue(favorited)
        await close(viewer, model)
    }

    func testMovingPastTheLastPhotoKeepsCommandsWorking() async throws {
        let (model, transport, root) = try await makeModel("RatingAtEnd")
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let viewer = try await viewer(model, transport)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)

        viewer.navigatePrevious()
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [1], rating: 3)], transport)
        XCTAssertFalse(viewer.isMoving)
        await close(viewer, model)
    }

    func testRatingAPhotoThatIsNotLoadedYetIsReported() async throws {
        let (model, transport, root) = try await makeModel("RatingUnloaded", transport: RatingTransport(withheldDay: true))
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let viewer = try await viewer(model, transport)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)

        viewer.navigateToOrdinal(4)
        model.setSelectionRating(3)
        let reported = await waitUntil { model.activity.entries.contains { $0.phase.needsAttention } }
        XCTAssertTrue(reported, "the rating is neither lost silently nor given to the previous photo")
        let calls = await transport.writeCalls
        XCTAssertEqual(calls, [])
        await transport.releaseWithheldDay()
        await close(viewer, model)
    }

    private func stackedView(_ model: LibraryModel, unrated: Bool = false) async throws -> (LibraryFilterModel, PhotoCollectionDescriptor) {
        let filter = LibraryFilterModel()
        filter.configure(library: model, source: library)
        if unrated { filter.ratingChoice = .unrated; filter.apply() }
        filter.setStacking(StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .processed))
        let stacked = await waitUntil { filter.activeCollection.flatMap { model.filterMembership(for: $0) }?.first == [1, 3, 4] }
        XCTAssertTrue(stacked)
        return (filter, try XCTUnwrap(filter.activeCollection))
    }

    private func show(_ id: Int64, in viewer: PhotoViewerPresentation, of model: LibraryModel, next: Bool = true) async {
        next ? viewer.navigateNext() : viewer.navigatePrevious()
        let shown = await waitUntil { viewer.state?.item?.id == id && model.canAnnotate }
        XCTAssertTrue(shown, "photo \(id) is shown and can be rated")
    }

    private func close(_ viewer: PhotoViewerPresentation, _ model: LibraryModel) async {
        model.setActiveViewer(nil)
        XCTAssertTrue(viewer.close())
        await viewer.session.close()
    }

    func testViewerRatesWhileItsStackedViewStillAddsDays() async throws {
        let (model, transport, root) = try await makeModel("RatingGrowing", transport: RatingTransport(withheldDay: true))
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let (filter, collection) = try await stackedView(model)
        let viewer = try await viewer(model, transport, in: collection)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)

        await transport.releaseWithheldDay()
        let grown = await waitUntil { model.filterMembership(for: collection) == [[1, 3, 4], [5]] }
        XCTAssertTrue(grown)
        let album = model.viewerAlbumSnapshot(collection: collection, fingerprint: viewer.index.fingerprint, ordinal: 0, itemID: 3)
        XCTAssertEqual(album?.selectedOrdinals, [1], "album commands find the photo in the grown view")
        XCTAssertEqual(album?.indexFingerprint, model.snapshot(for: collection)?.fingerprint)
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [1, 2], rating: 3)], transport)
        await show(3, in: viewer, of: model)
        model.setSelectionRating(4)
        await waitForWrites([.init(ids: [1, 2], rating: 3), .init(ids: [3], rating: 4)], transport)
        XCTAssertTrue(model.activity.attention.isEmpty)
        await close(viewer, model)
        await filter.end()
    }

    /// Rating a photo takes it out of an Unrated view, which must not stop the ratings after it.
    func testViewerRatesThroughAnUnratedView() async throws {
        let (model, transport, root) = try await makeModel("RatingUnrated")
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let filter = LibraryFilterModel()
        filter.configure(library: model, source: library)
        filter.ratingChoice = .unrated
        filter.apply()
        let applied = await waitUntil { filter.activeCollection.flatMap { model.filterMembership(for: $0) } == [[1, 2, 3, 4]] }
        XCTAssertTrue(applied)
        let collection = try XCTUnwrap(filter.activeCollection)
        let viewer = try await viewer(model, transport, in: collection)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)

        model.setSelectionRating(3)
        let left = await waitUntil { model.filterMembership(for: collection) == [[2, 3, 4]] }
        XCTAssertTrue(left)
        await show(2, in: viewer, of: model)
        model.setSelectionRating(4)
        let second = await waitUntil { model.filterMembership(for: collection) == [[3, 4]] }
        XCTAssertTrue(second)
        // Going back corrects the first rating.
        await show(1, in: viewer, of: model, next: false)
        model.setSelectionRating(5)
        await waitForWrites([.init(ids: [1], rating: 3), .init(ids: [2], rating: 4), .init(ids: [1], rating: 5)], transport)
        XCTAssertTrue(model.activity.attention.isEmpty)
        await close(viewer, model)
        await filter.end()
    }

    /// A changed timeline rebuilds a stacked view as a new collection, which the open viewer follows.
    func testViewerFollowsAStackedViewThatWasRebuilt() async throws {
        let (model, transport, root) = try await makeModel("RatingRebuilt")
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let (filter, collection) = try await stackedView(model)
        let viewer = try await viewer(model, transport, in: collection)
        model.setActiveViewer(viewer)
        await show(3, in: viewer, of: model)
        await show(4, in: viewer, of: model)

        await transport.deleteSecondPhoto()
        await model.refresh()
        let changed = await waitUntil { model.snapshot(for: .library(.personal))?.sections.first?.list.first?.itemCount == 3 }
        XCTAssertTrue(changed)
        filter.configure(library: model, source: library)
        let rebuilt = await waitUntil { filter.activeCollection.map { $0 != collection } ?? false }
        XCTAssertTrue(rebuilt)
        let replacement = try XCTUnwrap(filter.activeCollection)
        viewer.relocate(in: LibraryIndex(snapshot: try XCTUnwrap(model.snapshot(for: replacement))), of: replacement,
                        source: library, snapshotRevision: 0, allowNetwork: true)
        viewer.registrationRevision = model.snapshotRevision(for: replacement)
        let relocated = await waitUntil { viewer.state?.item?.id == 4 && viewer.state?.metadataVerified == false }
        XCTAssertTrue(relocated, "the rebuilt view starts from cached pages")
        XCTAssertFalse(model.canAnnotate)

        // The browser behind the viewer has the day read, which verifies the stacked view.
        let section = try XCTUnwrap(model.snapshot(for: library)?.sections.first)
        let repository = try XCTUnwrap(model.repository)
        for await _ in await repository.page(section, collection: library) {}
        let settled = await waitUntil {
            guard model.filterMembership(for: replacement) == [[1, 4]], let snapshot = model.snapshot(for: replacement) else { return false }
            viewer.catchUp(with: snapshot, source: self.library, registrationRevision: model.snapshotRevision(for: replacement))
            return viewer.state?.item?.id == 4 && viewer.state?.desiredLocation.ordinal == 1 && model.canAnnotate
        }
        XCTAssertTrue(settled)
        model.setSelectionRating(3)
        await waitForWrites([.init(ids: [4], rating: 3)], transport)
        await show(1, in: viewer, of: model, next: false)
        model.setSelectionRating(4)
        await waitForWrites([.init(ids: [4], rating: 3), .init(ids: [1, 2], rating: 4)], transport)
        XCTAssertTrue(model.activity.attention.isEmpty)
        await close(viewer, model)
        await filter.end()
    }

    /// Once a stack has left the view its other files are unknown, so it is not rated in part.
    func testViewerRefusesToRateAStackThatLeftItsView() async throws {
        let (model, transport, root) = try await makeModel("RatingLeftStack")
        defer { try? FileManager.default.removeItem(at: root) }
        await transport.releaseWrites()
        let (filter, collection) = try await stackedView(model, unrated: true)
        let viewer = try await viewer(model, transport, in: collection)
        model.setActiveViewer(viewer)
        let ready = await waitUntil { model.canAnnotate }
        XCTAssertTrue(ready)
        model.setSelectionRating(3)
        let left = await waitUntil { model.filterMembership(for: collection) == [[3, 4]] }
        XCTAssertTrue(left)
        model.setSelectionRating(4)
        let reported = await waitUntil { !model.activity.attention.isEmpty }
        XCTAssertTrue(reported)
        await waitForWrites([.init(ids: [1, 2], rating: 3)], transport)
        await close(viewer, model)
        await filter.end()
    }

    /// The browser can publish the same selection again once its timeline is verified.
    func testDeleteNoticesTheSelectionBecomingVerified() {
        let model = LibraryModel(), owner = UUID(), snapshot = TimelineSnapshot(sections: [RatingTransport.section])
        model.registerSessionCollection(library, snapshot: snapshot, source: library)
        func publish(verified: Bool) {
            model.installBrowserCommands(snapshot: BrowserCommandSnapshot(
                owner: owner, active: true, canOpen: true, canToggleFavorite: true, collection: library,
                indexFingerprint: snapshot.fingerprint, selectionGeneration: "gen:0", selectedOrdinals: IndexSet(integer: 0),
                knownItemIDsByOrdinal: [0: 1], timeline: verified ? snapshot : nil,
                authority: verified ? model.selectionAuthority(for: library) : nil), handler: nil)
        }
        publish(verified: false)
        final class Notice: @unchecked Sendable { var arrived = false }
        let notice = Notice()
        withObservationTracking { XCTAssertFalse(model.canDeleteSelection) } onChange: { notice.arrived = true }
        publish(verified: true)
        XCTAssertTrue(notice.arrived)
        XCTAssertEqual(model.canDeleteSelection, model.selectionAuthority(for: library) != nil)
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
