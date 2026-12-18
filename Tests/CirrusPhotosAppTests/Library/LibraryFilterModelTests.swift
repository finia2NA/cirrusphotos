import XCTest
@testable import CirrusPhotosApp
import PhotoCache
import SynologyAPI

@MainActor
final class LibraryFilterModelTests: XCTestCase {
    func testFilteredAlbumRetainsItsSourceForRemoval() {
        let library = LibraryModel()
        let filter = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        library.registerSessionCollection(filter, snapshot: TimelineSnapshot(sections: []), source: .album(42))
        XCTAssertEqual(library.capabilities(for: filter).sourceAlbumID, 42)
        XCTAssertNil(library.capabilities(for: .library(.personal)).sourceAlbumID)
        library.unregisterSessionCollection(filter)
        XCTAssertNil(library.capabilities(for: filter).sourceAlbumID)
    }

    func testSelectionFollowsIDsWhenFilterMembershipChanges() {
        var state = BrowserSelectionState()
        state.bind(to: "old")
        state.selection.replace(with: IndexSet([0, 2]))
        state.rebaseFilter(to: "new", oldMembership: [[1, 2], [3]], newMembership: [[9, 1, 2], [3]])
        XCTAssertEqual(state.selection.indexes, IndexSet([1, 3]))
        let generation = state.generation
        state.rebaseFilter(to: "new", oldMembership: [[9, 1, 2], [3]], newMembership: [[9, 2, 3]])
        XCTAssertEqual(state.selection.indexes, IndexSet([2]))
        XCTAssertNotEqual(state.generation, generation)
    }

    func testRebaseSelectsTheStackOfASelectedHiddenFile() {
        var state = BrowserSelectionState()
        state.bind(to: "old")
        state.selection.replace(with: IndexSet([1]))
        state.rebaseFilter(to: "new", oldMembership: [[1, 2, 3]], newMembership: [[1, 3]], stackMembers: [1: [2]])
        XCTAssertEqual(state.selection.indexes, IndexSet([0]))
    }

    func testFavoriteMarkCountsTheHiddenFilesOfAStack() throws {
        let library = LibraryModel()
        let stacked = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        func mark(shown: Bool, hiddenFavorites: Int, id: Int64 = 1) throws -> FavoriteMark {
            library.registerSessionCollection(stacked, snapshot: TimelineSnapshot(sections: []), stackMembers: [1: [2]],
                stackSummaries: [1: PhotoStackSummary(favoriteMembers: hiddenFavorites, filenames: ["A.JPG", "A.ARW"])])
            let item = try JSONDecoder().decode(PhotoItem.self, from: Data("""
            {"id":\(id),"filename":"A.JPG","time":0,"type":"photo","additional":{"favorite":\(shown)}}
            """.utf8))
            return library.favoriteMark(item, in: stacked)
        }
        XCTAssertEqual(try mark(shown: false, hiddenFavorites: 0), .none)
        XCTAssertEqual(try mark(shown: false, hiddenFavorites: 1), .some, "only a hidden file is a favorite")
        XCTAssertEqual(try mark(shown: true, hiddenFavorites: 0), .some, "only the shown file is a favorite")
        XCTAssertEqual(try mark(shown: true, hiddenFavorites: 1), .all)
        XCTAssertEqual(try mark(shown: true, hiddenFavorites: 0, id: 3), .all, "a photo outside a stack is one file")
        XCTAssertEqual(FavoriteMark(favorites: 2, files: 5), .some)
        XCTAssertEqual(FavoriteMark(favorites: 1, files: 0), .all)
    }

    func testFileCountIncludesTheHiddenFilesOfSelectedStacks() {
        let library = LibraryModel()
        let stacked = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        library.registerSessionCollection(stacked, snapshot: TimelineSnapshot(sections: []),
                                          filterMembership: [[1, 3], [4, 5]], stackMembers: [1: [2], 4: [6, 7]])
        func count(_ ordinals: IndexSet, in collection: PhotoCollectionDescriptor) -> Int {
            library.fileCount(of: PhotoSelectionSnapshot(collection: collection, timeline: TimelineSnapshot(sections: []),
                timelineFingerprint: "", selectedOrdinals: ordinals, knownItemIDsByOrdinal: [:]))
        }
        XCTAssertEqual(count(IndexSet([0, 2]), in: stacked), 5, "stacks of two and three files")
        XCTAssertEqual(count(IndexSet([1, 3]), in: stacked), 2, "no stack is selected")
        XCTAssertEqual(count(IndexSet(0..<4), in: stacked), 7)
        XCTAssertEqual(count(IndexSet([0, 2]), in: .library(.personal)), 2)
    }

    func testStackingCarriesTheSelectionBothWays() async throws {
        let root = temporaryTestRoot("LibraryFilterStackSelection")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = TimelineSection(offset: 0, limit: 3,
            list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 3)])
        let photos = try [(1, "A.JPG"), (2, "A.ARW"), (3, "B.JPG")].map {
            try filterItem(id: $0.0, filename: $0.1, type: "photo", time: 1_713_571_200, folder: 10)
        }
        let repository = try CachedPhotosRepository(
            credentials: .init(username: "filter-stack-selection", password: "unused"), cacheRoot: root,
            transport: FilterModelTransport(snapshot: .init(sections: [section]), pages: [0: photos], delay: .zero))
        let library = LibraryModel(repository: repository)
        await library.load()
        let source = PhotoCollectionDescriptor.library(.personal)
        for await _ in await repository.page(section, collection: source) {}
        let filter = LibraryFilterModel()
        filter.configure(library: library, source: source)
        let sourceIndex = LibraryIndex(snapshot: try XCTUnwrap(library.snapshot(for: source)))
        var selected = BrowserSelectionState()
        selected.bind(to: sourceIndex.fingerprint)
        selected.selection.replace(with: IndexSet([1]))  // A.ARW
        library.setSelectionState(selected, for: source)

        filter.setStacking(StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .processed))
        let stacked = await waitUntil { filter.activeCollection != nil }
        XCTAssertTrue(stacked)
        let collection = try XCTUnwrap(filter.activeCollection)
        let membership = try XCTUnwrap(library.filterMembership(for: collection)).flatMap { $0 }
        let state = library.selectionState(for: collection)
        XCTAssertEqual(state.selection.indexes.map { membership[$0] }, [1], "the stack of the selected RAW")
        XCTAssertEqual(state.carriedFrom, source)

        filter.setStacking(nil)
        XCTAssertNil(filter.activeCollection)
        let unstacked = library.selectionState(for: source)
        XCTAssertEqual(unstacked.selection.indexes, IndexSet([0]), "only the shown JPEG")
        XCTAssertEqual(unstacked.carriedFrom, collection)
    }

    func testRangeValidationAcceptsDocumentedFormsAndRejectsInvalidBounds() {
        let model = LibraryFilterModel()
        model.apertureMin = "f/2.8"
        model.shutterMax = "1/250 s"
        XCTAssertTrue(model.canApply)
        model.isoMin = "800"
        model.isoMax = "400"
        XCTAssertFalse(model.canApply)
        model.isoMin = "nan"
        model.isoMax = ""
        XCTAssertFalse(model.canApply)
        model.isoMin = "100.5"
        XCTAssertFalse(model.canApply)
    }

    func testFileSizeValidationComparesBytesAcrossUnits() {
        let model = LibraryFilterModel()
        model.sizeMin = "500"; model.sizeMinUnit = .KB
        model.sizeMax = "2"; model.sizeMaxUnit = .MB
        XCTAssertTrue(model.canApply)
        model.sizeMin = "1"; model.sizeMinUnit = .GB
        XCTAssertFalse(model.canApply)
        model.sizeMin = "2000"; model.sizeMinUnit = .KB
        XCTAssertTrue(model.canApply, "equal bounds are a valid range")
        model.sizeMin = "0"
        XCTAssertFalse(model.canApply)
    }

    func testFileSizeValidationRejectsBoundsBeyondInt64() {
        let model = LibraryFilterModel()
        model.sizeMinUnit = .GB; model.sizeMaxUnit = .GB
        model.sizeMin = "9223372036"
        XCTAssertTrue(model.canApply)
        // Rounds to 2^63 bytes, one more than Int64 holds.
        model.sizeMin = "9223372036.854776"
        XCTAssertFalse(model.canApply)
        model.sizeMin = ""
        model.sizeMax = "1e300"
        XCTAssertFalse(model.canApply)
    }

    func testDraftActiveCriterionCountUsesFacetsRatherThanValues() {
        let model = LibraryFilterModel()
        model.draft.mediaKinds = [.photo, .video]
        model.draft.extensions = ["HIF", "HEIC"]
        XCTAssertEqual(model.draft.activeCriterionCount, 2)
    }

    func testLoadingSectionWithoutMatchesDoesNotRepublishFilteredCollection() async throws {
        let root = temporaryTestRoot("LibraryFilterNoMatch")
        defer { try? FileManager.default.removeItem(at: root) }
        let sections = [
            TimelineSection(offset: 0, limit: 1,
                list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 1)]),
            TimelineSection(offset: 0, limit: 1,
                list: [TimelineDay(year: 2024, month: 4, day: 19, itemCount: 1)]),
        ]
        let video = try filterItem(id: 1, filename: "clip.MOV", type: "video", time: 1_713_571_200)
        let photo = try filterItem(id: 2, filename: "photo.JPG", type: "photo", time: 1_713_484_800)
        let transport = FilterModelTransport(
            snapshot: TimelineSnapshot(sections: sections), pages: [0: [video], 1: [photo]], delay: .milliseconds(100)
        )
        let repository = try CachedPhotosRepository(
            credentials: .init(username: "filter-model", password: "unused"),
            baseURL: URL(string: "https://filter-model.example.invalid")!, cacheRoot: root,
            transport: transport
        )
        let library = LibraryModel(repository: repository)
        await library.load()

        let filter = LibraryFilterModel()
        filter.configure(library: library, source: .library(.personal))
        for await _ in await repository.page(sections[0], collection: .library(.personal)) {}
        let ingested = await waitUntil { filter.progress.verified == 1 }
        XCTAssertTrue(ingested)
        filter.draft.mediaKinds = [.video]
        filter.apply()
        let applied = await waitUntil { filter.activeCollection != nil }
        XCTAssertTrue(applied)
        let collection = try XCTUnwrap(filter.activeCollection)
        let revision = library.snapshotRevision(for: collection)
        filter.edgeDemand(syntheticSectionIndices: [0], direction: .older,
                          userScrollGeneration: 1)

        let loaded = await waitUntil { filter.progress.verified == 2 }
        XCTAssertTrue(loaded)
        XCTAssertEqual(library.snapshotRevision(for: collection), revision)
    }

    func testSwitchingSourcesClearsFilterAndWaitsForSourceMetadata() async throws {
        let root = temporaryTestRoot("LibraryFilterSourceSwitch")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 1)])
        let photo = try filterItem(id: 1, filename: "photo.JPG", type: "photo", time: 1_713_571_200)
        let repository = try CachedPhotosRepository(
            credentials: .init(username: "filter-switch", password: "unused"), cacheRoot: root,
            transport: FilterModelTransport(snapshot: .init(sections: [section]), pages: [0: [photo]], delay: .zero))
        let library = LibraryModel(repository: repository)
        await library.load()
        let filter = LibraryFilterModel()
        filter.configure(library: library, source: .library(.personal))
        filter.draft.mediaKinds = [.photo]
        filter.apply()
        let applied = await waitUntil { filter.activeCollection != nil }
        XCTAssertTrue(applied)
        filter.configure(library: library, source: .album(77))
        XCTAssertNil(filter.activeCollection)
        XCTAssertFalse(filter.isReady)
        XCTAssertNil(filter.activeCollection(for: .library(.personal)))
        filter.configure(library: library, source: .library(.personal))
        XCTAssertTrue(filter.isReady)
        XCTAssertFalse(filter.isActive)
    }

    private func filterItem(id: Int64, filename: String, type: String, time: Int64, folder: Int64 = 1) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(filename)","time":\(time),"type":"\(type)","folder_id":\(folder),
         "additional":{"resolution":{"width":1920,"height":1080}}}
        """.utf8))
    }

    func testAppliedFilterRebasesOnChangedTimelineWithoutDetaching() async throws {
        let root = temporaryTestRoot("LibraryFilterRebase")
        defer { try? FileManager.default.removeItem(at: root) }
        let older = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 1)])
        let newer = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 4, day: 21, itemCount: 1)])
        let first = try filterItem(id: 1, filename: "first.JPG", type: "photo", time: 1_713_571_200)
        let second = try filterItem(id: 2, filename: "second.JPG", type: "photo", time: 1_713_657_600)
        let transport = FilterModelTransport(snapshot: .init(sections: [older]), pages: [0: [first]], delay: .zero)
        let repository = try CachedPhotosRepository(
            credentials: .init(username: "filter-rebase", password: "unused"), cacheRoot: root, transport: transport)
        let library = LibraryModel(repository: repository)
        await library.load()
        let filter = LibraryFilterModel()
        filter.configure(library: library, source: .library(.personal))
        for await _ in await repository.page(older, collection: .library(.personal)) {}
        filter.draft.mediaKinds = [.photo]
        filter.apply()
        let applied = await waitUntil { filter.progress.matchCount == 1 && filter.activeCollection != nil }
        XCTAssertTrue(applied)
        let original = try XCTUnwrap(filter.activeCollection)

        await transport.replace(snapshot: .init(sections: [newer, older]), pages: [0: [second], 1: [first]])
        await library.refresh()
        let changed = await waitUntil { library.snapshot(for: .library(.personal))?.sections.count == 2 }
        XCTAssertTrue(changed)
        for await _ in await repository.page(newer, collection: .library(.personal)) {}
        filter.configure(library: library, source: .library(.personal))
        XCTAssertEqual(filter.activeCollection, original)

        let rebased = await waitUntil {
            filter.activeCollection != nil && filter.activeCollection != original && filter.progress.matchCount == 2
        }
        XCTAssertTrue(rebased)
        XCTAssertNil(filter.validationErrors["scan"])
    }

    func testSameTimelineAfterMetadataResetCreatesNewFilterObserver() async throws {
        let root = temporaryTestRoot("LibraryFilterReset")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 1)])
        let video = try filterItem(id: 1, filename: "clip.MOV", type: "video", time: 1_713_571_200)
        let transport = FilterModelTransport(snapshot: .init(sections: [section]),
                                             pages: [0: [video]], delay: .zero)
        let repository = try CachedPhotosRepository(
            credentials: .init(username: "filter-reset", password: "unused"),
            cacheRoot: root, transport: transport)
        let library = LibraryModel(repository: repository)
        await library.load()
        let filter = LibraryFilterModel()
        filter.configure(library: library, source: .library(.personal))
        for await _ in await repository.page(section, collection: .library(.personal)) {}
        let first = await waitUntil { filter.progress.verified == 1 }
        XCTAssertTrue(first)

        await library.clearMetadataCache()
        let reset = await waitUntil { library.metadataInvalidationRevision > 0 && library.timelineVerified(for: .library(.personal)) }
        XCTAssertTrue(reset)
        filter.configure(library: library, source: .library(.personal))
        let empty = await waitUntil { filter.progress.indexed == 0 }
        XCTAssertTrue(empty)
        for await _ in await repository.page(section, collection: .library(.personal)) {}
        let refreshed = await waitUntil { filter.progress.verified == 1 }
        XCTAssertTrue(refreshed)
    }
}

private actor FilterModelTransport: TestPhotosTransport {
    private(set) var snapshot: TimelineSnapshot
    private(set) var pages: [Int: [PhotoItem]]
    let delay: Duration

    func replace(snapshot: TimelineSnapshot, pages: [Int: [PhotoItem]]) {
        self.snapshot = snapshot
        self.pages = pages
    }

    init(snapshot: TimelineSnapshot, pages: [Int: [PhotoItem]], delay: Duration) {
        self.snapshot = snapshot
        self.pages = pages
        self.delay = delay
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        return try fixtureDayCatalog(collection == .library(.personal) ? snapshot : TimelineSnapshot(sections: []), initial: initial)
    }

    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {

        try await Task.sleep(for: delay)
        var rows: [PhotoItem] = []
        for (index, descriptor) in snapshot.sections.enumerated() {
            let raw = descriptor.list[0]
            let day = try CaptureDay(year: raw.year, month: raw.month, day: raw.day)
            if day <= request.newestDay && day >= request.oldestDay {
                rows += try (pages[index] ?? []).map { try fixtureItem($0, on: day) }
            }
        }
        return CollectionBatchResult(items: rows, profile: fields)
    }
}
