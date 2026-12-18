import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

private actor StackSourceTransport: TestPhotosTransport {
    let rows: [Int64: PhotoItem]
    init(_ items: [PhotoItem]) { rows = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }) }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { ids.compactMap { rows[$0] } }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        throw TestFailure("Derived IDs use the detail lookup")
    }
}

/// Synthetic values only: no real photos are used as fixtures.
final class PhotoStackingTests: XCTestCase {
    private static let rawFirst = StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .raw)!

    private func values(_ filename: String, folder: Int64? = 10, time: Int64 = 1_000,
                        kind: PhotoMediaKind = .photo) -> LibraryFilterValues {
        LibraryFilterValues(filename: filename, filenameKey: filename.lowercased(), mediaKind: kind, camera: nil, lens: nil,
                            fileExtension: LibraryFilterParsing.fileExtension(filename), megapixels: nil, bytes: nil,
                            iso: nil, focalLengthMM: nil, aperture: nil, exposureSeconds: nil,
                            folderID: folder, captureTime: time)
    }

    /// Stacks as filenames, shown member first, sorted for comparison.
    private func stacks(_ files: [LibraryFilterValues], _ rule: StackingRule) -> [[String]] {
        PhotoStackGrouper.stacks(files, itemIDs: files.indices.map(Int64.init), rule: rule)
            .map { $0.map { files[$0].filename! } }
            .sorted { $0[0] < $1[0] }
    }

    private func rule(_ candidates: StackingCandidates, _ match: StackingMatch = .nameAndFolder,
                      _ display: StackingDisplay = .processed) -> StackingRule {
        StackingRule(candidates: candidates, match: match, display: display)!
    }

    func testOffHasNoRule() {
        XCTAssertNil(StackingRule(candidates: .off, match: .nameAndFolder, display: .processed))
    }

    func testRAWOnlyCandidatesNeedARAWFile() {
        let files = [values("A.ARW"), values("A.JPG"), values("B.JPG"), values("B.PNG")]
        XCTAssertEqual(stacks(files, rule(.rawWithOthers)), [["A.JPG", "A.ARW"]])
        XCTAssertEqual(stacks(files, rule(.allPhotos)), [["A.JPG", "A.ARW"], ["B.JPG", "B.PNG"]])
    }

    func testVideosLivePhotosAndOtherFoldersNeverStack() {
        let files = [values("A.ARW"), values("A.MOV", kind: .video), values("A.HEIC", kind: .livePhoto),
                     values("A.JPG", folder: 11), values("C.ARW", folder: nil), values("C.JPG", folder: nil)]
        XCTAssertEqual(stacks(files, rule(.allPhotos)), [])
    }

    func testStemsCompareCaseInsensitively() {
        XCTAssertEqual(stacks([values("img_1.arw"), values("IMG_1.jpg")], rule(.rawWithOthers)), [["IMG_1.jpg", "img_1.arw"]])
    }

    func testCaptureTimeSplitsAfterTwoSeconds() {
        let close = [values("A.ARW", time: 100), values("A.JPG", time: 102)]
        XCTAssertEqual(stacks(close, rule(.rawWithOthers, .nameFolderAndTime)), [["A.JPG", "A.ARW"]])
        let apart = [values("A.ARW", time: 100), values("A.JPG", time: 103)]
        XCTAssertEqual(stacks(apart, rule(.rawWithOthers, .nameFolderAndTime)), [])
        XCTAssertEqual(stacks(apart, rule(.rawWithOthers)), [["A.JPG", "A.ARW"]])
    }

    func testProcessedOrderPrefersTIFFThenJPEGThenHEICThenPNG() {
        let files = [values("A.png"), values("A.HIF"), values("A.jpeg"), values("A.TIF"), values("A.ARW")]
        XCTAssertEqual(stacks(files, rule(.rawWithOthers)), [["A.TIF", "A.jpeg", "A.HIF", "A.png", "A.ARW"]])
        XCTAssertEqual(stacks([values("B.webp"), values("B.heic"), values("B.DNG")], rule(.rawWithOthers)),
                       [["B.heic", "B.webp", "B.DNG"]])
    }

    func testRAWOrderPrefersDNGAndFallsBackToProcessed() {
        let files = [values("A.JPG"), values("A.RAF"), values("A.DNG"), values("B.ARW"), values("B.JPG"), values("C.JPG"), values("C.TIF")]
        XCTAssertEqual(stacks(files, rule(.allPhotos, .nameAndFolder, .raw)),
                       [["A.DNG", "A.RAF", "A.JPG"], ["B.ARW", "B.JPG"], ["C.TIF", "C.JPG"]])
    }

    func testFilterRunsBeforeStacking() async throws {
        let root = temporaryTestRoot("stack-filter-first"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.TIF"), item(2, "A.JPG"), item(3, "A.ARW"), item(4, "B.JPG")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter(extensions: ["ARW", "JPG"])
        filter.stacking = rule(.rawWithOthers)
        let registration = await controller.apply(filter)
        XCTAssertEqual(Set(registration.referencesBySection.flatMap { $0 }.map(\.itemID)), [2, 4])
        XCTAssertEqual(registration.stackMembers.mapValues { $0.map(\.itemID) }, [2: [3]])
        var unfiltered = LibraryFilter()
        unfiltered.stacking = rule(.rawWithOthers)
        let all = await controller.apply(unfiltered)
        XCTAssertEqual(Set(all.referencesBySection.flatMap { $0 }.map(\.itemID)), [1, 4])
        XCTAssertEqual(all.stackMembers[1].map { Set($0.map(\.itemID)) }, [2, 3])
        await controller.shutdown()
    }

    func testCompressedJPEGUsesTheFirstConvertibleProcessedFileElseTheRAW() throws {
        func source(_ names: [String]) throws -> String? {
            let files = try names.enumerated().map { try item(Int64($0.offset + 1), $0.element) }
            return StackCompressedJPEGSource.file(in: files)?.filename
        }
        XCTAssertEqual(try source(["A.ARW", "A.HIF", "A.JPG"]), "A.JPG", "the NAS returns HEIC unconverted")
        XCTAssertEqual(try source(["A.ARW", "A.JPG", "A.TIF"]), "A.TIF", "display order")
        XCTAssertEqual(try source(["A.HEIC", "A.PNG"]), "A.PNG")
        XCTAssertEqual(try source(["A.RAF", "A.HIF"]), "A.RAF")
        XCTAssertEqual(try source(["A.CR3", "A.DNG"]), "A.DNG")
        XCTAssertEqual(try source(["A.HEIC"]), "A.HEIC")
    }

    func testRegistrationCountsFavoritedHiddenFiles() async throws {
        let root = temporaryTestRoot("stack-favorites"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG"), item(2, "A.ARW", favorite: true), item(3, "B.JPG", favorite: true),
                          item(4, "B.ARW")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = rule(.rawWithOthers)
        let registration = await controller.apply(filter)
        XCTAssertEqual(registration.stackSummaries.mapValues(\.favoriteMembers), [1: 1, 3: 0], "the shown file's own state is on its item")
        XCTAssertEqual(registration.stackSummaries[1]?.filenames, ["A.JPG", "A.ARW"])
        XCTAssertEqual(registration.stackSummaries[1]?.fileExtensions, ["jpg", "arw"])

        let events = await controller.observe()
        await repository.publishItemChange(PhotoItemChange(items: [:], favoriteValues: [4: true, 2: false],
                                                           scope: map.descriptor.contentScope))
        var updated: [Int64: Int]?
        for await event in events {
            let favorites = event.registration?.stackSummaries.mapValues(\.favoriteMembers)
            guard let favorites, favorites != [1: 1, 3: 0] else { continue }
            updated = favorites
            break
        }
        XCTAssertEqual(updated, [1: 0, 3: 1], "favoriting a hidden file counts it; unfavoriting one drops it")
        await controller.shutdown()
    }

    func testSelectionResolvesVerifiedStackMembersAndKeepsItemsAligned() async throws {
        let root = temporaryTestRoot("stack-selection"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG"), item(2, "A.ARW"), item(3, "B.JPG")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = Self.rawFirst
        let registration = await controller.apply(filter)
        let authority = try await repository.registerLibraryFilter(registration)
        let shownIDs = registration.referencesBySection.flatMap { $0 }.map(\.itemID)
        XCTAssertEqual(Set(shownIDs), [2, 3])
        let selection = PhotoSelectionSnapshot(collection: registration.descriptor, timeline: registration.snapshot,
            timelineFingerprint: LibraryIndex(snapshot: registration.snapshot).fingerprint,
            selectedOrdinals: IndexSet(0..<2), knownItemIDsByOrdinal: [:], authority: authority)
        let receipt = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection)
        let resolved = try XCTUnwrap(receipt)
        XCTAssertEqual(resolved.items.map(\.id), shownIDs)
        XCTAssertEqual(resolved.stackMembers.mapValues { $0.map(\.id) }, [2: [1]])
        XCTAssertEqual(Set(resolved.itemsIncludingStackMembers.map(\.id)), [1, 2, 3])
        let favorite = await SelectionFavoriteResolver(repository: repository).resolve(selection)
        XCTAssertEqual(Set(favorite?.affectedIDs ?? []), [1, 2, 3])
        let annotation = await SelectionAnnotationResolver(repository: repository).resolve(selection)
        XCTAssertEqual(Set(annotation?.itemIDs ?? []), [1, 2, 3])
        let members = await StackMemberResolver(repository: repository).members(of: 2, in: registration.descriptor)
        XCTAssertEqual(members?.map(\.id), [1])
        let none = await StackMemberResolver(repository: repository).members(of: 3, in: registration.descriptor)
        XCTAssertEqual(none?.map(\.id), [])
        await controller.shutdown()
    }

    func testSelectionInfoTotalsIncludeHiddenStackFiles() async throws {
        let root = temporaryTestRoot("stack-info"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG", size: 100), item(2, "A.ARW", size: 1_000), item(3, "B.JPG", size: 10)]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = rule(.rawWithOthers)
        let registration = await controller.apply(filter)
        _ = try await repository.registerLibraryFilter(registration)
        var final: SelectionInfo?
        for await info in SelectionInfoResolver(repository: repository).resolve(
            collection: registration.descriptor, snapshot: registration.snapshot, selectedOrdinals: IndexSet(0..<2)) {
            final = info
        }
        let info = try XCTUnwrap(final)
        XCTAssertEqual(info.itemCount, 2)
        XCTAssertEqual(info.photoCount, 2)
        XCTAssertEqual(info.stackMemberCount, 1)
        XCTAssertEqual(info.cumulativeSize, 1_110)
        await controller.shutdown()
    }

    func testUnverifiedMemberFailsTheSelection() async throws {
        let root = temporaryTestRoot("stack-unverified"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG"), item(2, "A.ARW")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = rule(.rawWithOthers)
        var registration = await controller.apply(filter)
        registration.stackMembers = registration.stackMembers.mapValues { $0.map {
            LibraryFilterReference(sourceSectionIndex: $0.sourceSectionIndex, sourcePageOffset: $0.sourcePageOffset,
                                   itemID: $0.itemID, sourceVerified: false)
        } }
        let authority = try await repository.registerLibraryFilter(registration)
        let selection = PhotoSelectionSnapshot(collection: registration.descriptor, timeline: registration.snapshot,
            timelineFingerprint: LibraryIndex(snapshot: registration.snapshot).fingerprint,
            selectedOrdinals: IndexSet(integer: 0), knownItemIDsByOrdinal: [:], authority: authority)
        let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection)
        XCTAssertNil(resolved)
        let members = await StackMemberResolver(repository: repository).members(of: 1, in: registration.descriptor)
        XCTAssertNil(members)
        await controller.shutdown()
    }

    func testSelectionFollowsItsItemsThroughAReRegistration() async throws {
        let root = temporaryTestRoot("stack-rebase"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG"), item(2, "A.ARW"), item(3, "B.JPG")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = Self.rawFirst
        let registration = await controller.apply(filter)
        let authority = try await repository.registerLibraryFilter(registration)
        let shownIDs = registration.referencesBySection.flatMap { $0 }.map(\.itemID)
        // The scan re-registers the filter with the shown photos in another order.
        let moved = reregistered(registration, references: registration.referencesBySection.map { $0.reversed() })
        try await repository.replaceLibraryFilterSnapshot(moved)
        for id in [2, 3] as [Int64] {
            let ordinal = try XCTUnwrap(shownIDs.firstIndex(of: id))
            let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection(registration, authority, ordinal))
            XCTAssertEqual(resolved?.items.map(\.id), [id], "the selection keeps the photo it was made on")
            XCTAssertEqual(resolved?.stackMembers.mapValues { $0.map(\.id) }, id == 2 ? [2: [1]] : [:])
            XCTAssertEqual(resolved?.timelineFingerprint, LibraryIndex(snapshot: moved.snapshot).fingerprint)
        }
        await controller.shutdown()
    }

    func testSelectionFailsWhenItsStackChangedInAReRegistration() async throws {
        let root = temporaryTestRoot("stack-rebase-changed"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG"), item(2, "A.ARW"), item(3, "B.JPG")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = Self.rawFirst
        let registration = await controller.apply(filter)
        let authority = try await repository.registerLibraryFilter(registration)
        let shownIDs = registration.referencesBySection.flatMap { $0 }.map(\.itemID)
        try await repository.replaceLibraryFilterSnapshot(reregistered(registration, stackMembers: [2: []]))
        let stack = try XCTUnwrap(shownIDs.firstIndex(of: 2))
        let changed = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection(registration, authority, stack))
        XCTAssertNil(changed, "a stack whose hidden files changed is not the one that was selected")
        let single = try XCTUnwrap(shownIDs.firstIndex(of: 3))
        let unchanged = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection(registration, authority, single))
        XCTAssertEqual(unchanged?.items.map(\.id), [3])
        await controller.shutdown()
    }

    func testCriteriaFilterSelectionFollowsItsItemsThroughAReRegistration() async throws {
        let root = temporaryTestRoot("filter-rebase"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try [item(1, "A.JPG"), item(2, "B.JPG"), item(3, "C.ARW")]
        let (repository, map) = try await mapSource(photos, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        let registration = await controller.apply(LibraryFilter(extensions: ["JPG"]))
        XCTAssertNil(registration.filter.stacking)
        XCTAssertTrue(registration.stackMembers.isEmpty)
        let authority = try await repository.registerLibraryFilter(registration)
        let shownIDs = registration.referencesBySection.flatMap { $0 }.map(\.itemID)
        XCTAssertEqual(Set(shownIDs), [1, 2])
        // The scan re-registers the filter with the shown photos in another order.
        try await repository.replaceLibraryFilterSnapshot(
            reregistered(registration, references: registration.referencesBySection.map { $0.reversed() }))
        let both = PhotoSelectionSnapshot(collection: registration.descriptor, timeline: registration.snapshot,
            timelineFingerprint: LibraryIndex(snapshot: registration.snapshot).fingerprint,
            selectedOrdinals: IndexSet(0..<2), knownItemIDsByOrdinal: [:], authority: authority)
        let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(both)
        XCTAssertEqual(Set(resolved?.items.map(\.id) ?? []), [1, 2])
        XCTAssertEqual(resolved?.stackMembers.isEmpty, true)

        // A later step no longer shows photo 2 where it was: only a selection without it follows.
        let replaced = registration.referencesBySection.map { $0.map { reference in
            reference.itemID == 2 ? LibraryFilterReference(sourceSectionIndex: reference.sourceSectionIndex,
                                                           sourcePageOffset: reference.sourcePageOffset, itemID: 3) : reference
        } }
        try await repository.replaceLibraryFilterSnapshot(reregistered(registration, references: replaced))
        let gone = try XCTUnwrap(shownIDs.firstIndex(of: 2))
        let missing = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection(registration, authority, gone))
        XCTAssertNil(missing, "a photo the filter no longer shows is not resolved")
        let kept = try XCTUnwrap(shownIDs.firstIndex(of: 1))
        let followed = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection(registration, authority, kept))
        XCTAssertEqual(followed?.items.map(\.id), [1])
        await controller.shutdown()
    }

    // MARK: Rotation

    private func photo(_ id: Int64, orientation: Int, original: Int, width: Int = 4000, height: Int = 3000) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(id).JPG","time":1000,"type":"photo",
         "additional":{"resolution":{"width":\(width),"height":\(height)},"orientation":\(orientation),
                       "orientation_original":\(original)}}
        """.utf8))
    }

    private func plan(shown: PhotoItem, members: [PhotoItem], _ direction: PhotoRotationDirection) -> CachedPhotosRepository.StackRotationPlan {
        CachedPhotosRepository.stackRotationPlan(SelectionRotationAction(
            itemIDs: [shown.id], sectionsByID: [:], collection: .library(.personal), itemsByID: [shown.id: shown],
            stackMembersByID: [shown.id: members]), direction: direction)
    }

    func testMembersWithEqualOriginalsReachTheShownOrientation() throws {
        // The RAW was turned once already; the JPEG not. Turning the JPEG clockwise needs no RAW write.
        let result = plan(shown: try photo(1, orientation: 1, original: 1), members: [try photo(2, orientation: 6, original: 1)], .clockwise)
        XCTAssertEqual(result.turns, [1: 1])
        let back = plan(shown: try photo(1, orientation: 1, original: 1), members: [try photo(2, orientation: 6, original: 1)], .counterClockwise)
        XCTAssertEqual(back.turns, [1: 3, 2: 2], "a half turn is planned for the member")
    }

    func testPreRotatedExportTurnsRelativeToItsOwnOriginal() throws {
        // The converter rotated the pixels (1/1) while the RAW keeps its EXIF orientation (6/6).
        let result = plan(shown: try photo(1, orientation: 1, original: 1), members: [try photo(2, orientation: 6, original: 6)], .clockwise)
        XCTAssertEqual(result.turns, [1: 1, 2: 1])
        XCTAssertEqual(result.ids, [1, 2])
    }

    func testTurnedItemsLeaveOutMembersThatAlreadyMatch() throws {
        let action = SelectionRotationAction(
            itemIDs: [1], sectionsByID: [:], collection: .library(.personal), itemsByID: [1: try photo(1, orientation: 1, original: 1)],
            stackMembersByID: [1: [try photo(2, orientation: 1, original: 1), try photo(3, orientation: 6, original: 1)]])
        XCTAssertEqual(action.turnedItems(.clockwise).map(\.id), [1, 2])
        XCTAssertEqual(action.turnedItems(.counterClockwise).map(\.id), [1, 2, 3])
    }

    func testUnreadMemberTakesTheShownTurn() throws {
        let unread = try photo(2, orientation: 1, original: 6, width: 0, height: 0)
        let result = plan(shown: try photo(1, orientation: 6, original: 1), members: [unread], .counterClockwise)
        XCTAssertEqual(result.turns, [1: 3, 2: 3])
    }

    func testMemberOutsideItsMirroringCycleIsReported() throws {
        let result = plan(shown: try photo(1, orientation: 1, original: 1), members: [try photo(2, orientation: 7, original: 1)], .clockwise)
        XCTAssertEqual(result.turns, [1: 1])
        XCTAssertEqual(result.unmatched, 1)
    }

    // MARK: Helpers

    private func selection(_ registration: LibraryFilterRegistration, _ authority: PhotoSelectionAuthority,
                           _ ordinal: Int) -> PhotoSelectionSnapshot {
        PhotoSelectionSnapshot(collection: registration.descriptor, timeline: registration.snapshot,
            timelineFingerprint: LibraryIndex(snapshot: registration.snapshot).fingerprint,
            selectedOrdinals: IndexSet(integer: ordinal), knownItemIDsByOrdinal: [:], authority: authority)
    }

    /// The registration as a later scan step publishes it for the same filter.
    private func reregistered(_ registration: LibraryFilterRegistration, references: [[LibraryFilterReference]]? = nil,
                              stackMembers: [Int64: [LibraryFilterReference]]? = nil) -> LibraryFilterRegistration {
        LibraryFilterRegistration(descriptor: registration.descriptor, snapshot: registration.snapshot,
            referencesBySection: references ?? registration.referencesBySection, filter: registration.filter,
            revision: registration.revision + 1, sourceFingerprint: registration.sourceFingerprint,
            sourceCollection: registration.sourceCollection, stackMembers: stackMembers ?? registration.stackMembers,
            stackSummaries: registration.stackSummaries)
    }

    private func item(_ id: Int64, _ filename: String, folder: Int64 = 10, size: Int64 = 1,
                      favorite: Bool = false) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(filename)","folder_id":\(folder),"time":1704067200,"type":"photo","filesize":\(size),
         "additional":{"gps":{"latitude":10,"longitude":20},"favorite":\(favorite)}}
        """.utf8))
    }

    /// A map filter over `items` as the stacked view's source, with every item verified this run.
    private func mapSource(_ items: [PhotoItem], root: URL) async throws -> (CachedPhotosRepository, MapFilterRegistration) {
        let repository = try CachedPhotosRepository(credentials: .init(username: "stack", password: "unused"), cacheRoot: root,
                                                    transport: StackSourceTransport(items))
        try await repository.initializeMetadataEngine()
        let namespace = await repository.personalMetadataNamespace
        _ = try await repository.store.storeMetadataDetails(items, namespace: namespace, currentRun: repository.runID,
                                                            admission: repository.store.metadataAdmission(namespace))
        let records = try await repository.store.metadataCachedLocations(namespace)
        let value = await repository.acceptLocationRecords(records, space: .personal)
        return (repository, try await repository.registerMapFilter(itemIDs: items.map(\.id), locationRevision: value.revision))
    }
}
