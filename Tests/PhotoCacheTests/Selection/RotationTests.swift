import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import SynologyAPI
@testable import PhotoCache

final class RotationTests: XCTestCase {
    func testIncomingAlbumCannotMutatePersonalPhotoWithSameID() async throws {
        let root = temporaryTestRoot("IncomingMutationGuard")
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try item(1)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: photo)
        let repository = try repository(transport, root: root)
        let collection = PhotoCollectionDescriptor.incomingAlbum(ownerID: 2, albumID: 3)
        let action = SelectionRotationAction(itemIDs: [1], sectionsByID: [:],
                                             collection: collection, itemsByID: [1: photo])
        do {
            try await repository.rotate(action, direction: .clockwise)
            XCTFail("An incoming album must not authorize personal photo rotation")
        } catch {}
        let calls = await transport.rotateCalls
        XCTAssertTrue(calls.isEmpty)
        let stream = await repository.rotateThumbnails(action, direction: .clockwise)
        var finished = false
        for await update in stream {
            if update.stage == .finished { finished = true; XCTAssertFalse(update.failures.isEmpty) }
        }
        XCTAssertTrue(finished)
    }

    private func item(_ id: Int64, key: String = "old", orientation: Int = 1,
                      width: Int = 400, height: Int = 300) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(id).jpg","time":1712102400,"type":"photo","additional":{"thumbnail":{"unit_id":\(id + 100),"cache_key":"\(key)","sm":"ready","m":"ready","xl":"ready"},"resolution":{"width":\(width),"height":\(height)},"orientation":\(orientation),"orientation_original":1}}
        """.utf8))
    }

    private func repository(_ transport: RotationTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(
            credentials: SynologyCredentials(username: "rotation", password: "pw"),
            budget: 100_000_000, cacheRoot: root, transport: transport
        )
    }

    func testNormalRotationAdoptsAuthoritativeDescriptorAndCacheKey() async throws {
        let root = temporaryTestRoot("RotationSuccess")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(1)
        let refreshed = try item(1, key: "new", orientation: 6, width: 300, height: 400)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: refreshed)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [1], sectionsByID: [1: section],
                                             collection: .library(.personal), itemsByID: [1: original])
        let store = await repository.store
        try await seedMetadataPage([original], section: section, repository: repository)
        try await repository.rotate(action, direction: .clockwise)
        let calls = await transport.rotateCalls
        XCTAssertEqual(calls.first?.0, [1])
        XCTAssertEqual(calls.first?.1, .clockwise)
        let cachedItems = try await store.metadataPage(try DayPageAddress(section: section, collection: .library(.personal)), namespace: repository.personalMetadataNamespace, currentRun: repository.runID)?.completeItems ?? []
        XCTAssertEqual(cachedItems.first?.additional?.thumbnail?.cacheKey, "new")
        XCTAssertEqual(cachedItems.first?.additional?.resolution?.width, 300)
    }

    func testRotationMarksOwnedAlbumCopiesStale() async throws {
        let root = temporaryTestRoot("RotationAlbumCopy")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(1)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: try item(1, key: "new", orientation: 6, width: 300, height: 400))
        let repository = try repository(transport, root: root)
        let run = await repository.runID
        let section = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        for collection in [PhotoCollectionDescriptor.library(.personal), .album(54)] {
            try await seedMetadataPage([original], section: section, repository: repository, collection: collection, validatedRun: run)
        }
        func album() async throws -> PhotoPageSnapshot? {
            try await repository.store.metadataPage(DayPageAddress(section: section, collection: .album(54)),
                                                    namespace: repository.metadataNamespace(for: .album(54)), currentRun: run)
        }
        let before = try await album()
        XCTAssertEqual(before?.verified, true, "The fixture starts verified")
        try await repository.rotate(SelectionRotationAction(itemIDs: [1], sectionsByID: [1: section], collection: .library(.personal),
                                                            itemsByID: [1: original]), direction: .clockwise)
        let after = try await album()
        XCTAssertTrue(after?.slots.first?.item?.additional?.thumbnail?.cacheKey == "new" || after?.verified == false,
                      "An outdated copy must not stay verified")
    }

    /// A page re-read from the cache while the write runs keeps the expected orientation.
    func testPageReadDuringRotationShowsProjection() async throws {
        let root = temporaryTestRoot("RotationPendingPage")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(3)
        let refreshed = try item(3, key: "new", orientation: 6, width: 300, height: 400)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: refreshed)
        await transport.blockRotate()
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [3], sectionsByID: [3: section],
                                             collection: .library(.personal), itemsByID: [3: original])
        try await seedMetadataPage([original], section: section, repository: repository)
        let rotation = Task { try await repository.rotate(action, direction: .clockwise) }
        await transport.waitUntilRotateRequested()

        func shownItem() async -> PhotoItem? {
            var shown: PhotoItem?
            for await event in await repository.page(section, collection: .library(.personal), allowNetwork: false) {
                if case .value(let page, _) = event { shown = page.slots.first?.item }
            }
            return shown
        }
        let during = await shownItem()
        XCTAssertEqual(during?.pendingRotationQuarterTurns, 1)
        XCTAssertEqual(during?.additional?.resolution?.width, 300)

        await transport.releaseRotate()
        try await rotation.value
        let after = await shownItem()
        XCTAssertEqual(after?.pendingRotationQuarterTurns, 0)
        XCTAssertEqual(after?.additional?.thumbnail?.cacheKey, "new")
    }

    func testNormalRotationFailureRollsBackCachedMetadata() async throws {
        let root = temporaryTestRoot("RotationRollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(2)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: original, failRotate: true)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [2], sectionsByID: [2: section],
                                             collection: .library(.personal), itemsByID: [2: original])
        let store = await repository.store
        try await seedMetadataPage([original], section: section, repository: repository)
        do {
            try await repository.rotate(action, direction: .clockwise)
            XCTFail("Expected rotation failure")
        } catch {}
        let page = try await store.metadataPage(try DayPageAddress(section: section, collection: .library(.personal)), namespace: repository.personalMetadataNamespace, currentRun: repository.runID)
        let item = try XCTUnwrap(page?.slots.first?.item)
        XCTAssertEqual(item.additional?.thumbnail?.cacheKey, "old")
        XCTAssertEqual(item.additional?.resolution?.width, 400)
        XCTAssertEqual(item.additional?.orientation, 1)
    }

    func testLibraryFilterRotationPatchesAuthoritativeSourceForRederivation() async throws {
        let root = temporaryTestRoot("LibraryFilterRotation")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(31)
        let refreshed = try item(31, key: "rotated", orientation: 6, width: 300, height: 400)
        let sourceSection = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let sourceSnapshot = TimelineSnapshot(sections: [sourceSection])
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: refreshed,
                                          timelineSnapshot: sourceSnapshot, pageItems: [original])
        let repository = try repository(transport, root: root)
        for await _ in await repository.timeline(collection: .library(.personal)) {}

        try await seedMetadataPage([original], section: sourceSection, repository: repository)

        let built = DayGroupedTimelineBuilder.build(entries: [.init(id: original.id, time: original.time)])
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        let registration = LibraryFilterRegistration(
            descriptor: descriptor, snapshot: built.snapshot,
            referencesBySection: [[.init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: original.id)]],
            filter: LibraryFilter(mediaKinds: [.photo]), revision: 1, sourceFingerprint: LibraryIndex(snapshot: .init(sections: [sourceSection])).fingerprint, sourceCollection: .library(.personal))
        try await repository.registerLibraryFilter(registration)
        let filteredSection = try XCTUnwrap(built.snapshot.sections.first)
        let action = SelectionRotationAction(itemIDs: [original.id],
            sectionsByID: [original.id: filteredSection], collection: descriptor,
            itemsByID: [original.id: original])

        try await repository.rotate(action, direction: .clockwise)
        // Re-registering evicts the in-memory derived page. The next derivation must
        // therefore observe the patched authoritative Personal Library cache.
        try await repository.replaceLibraryFilterSnapshot(registration)
        var rederived: [PhotoItem] = []
        for await event in await repository.page(filteredSection, collection: descriptor,
                                                  allowNetwork: false) {
            if case .value(let items, _) = event { let items = items.completeItems ?? []; rederived = items }
        }
        XCTAssertEqual(rederived.first?.additional?.thumbnail?.cacheKey, "rotated")
        XCTAssertEqual(rederived.first?.additional?.orientation, 6)
    }

    func testThumbnailUploadFailureRestoresRegeneratingUnit() async throws {
        let root = temporaryTestRoot("RotationRestore")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(7)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: original, failUpload: true)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [7], sectionsByID: [7: section],
                                             collection: .library(.personal), itemsByID: [7: original])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.rotateThumbnails(action, direction: .counterClockwise) {
            final = progress
        }
        XCTAssertEqual(final?.stage, .finished)
        XCTAssertEqual(final?.failures.count, 1)
        let restored = await transport.restoredUnits
        let uploaded = await transport.uploadedUnits
        XCTAssertEqual(restored, [[107]])
        XCTAssertEqual(uploaded, [107])
    }

    func testThumbnailWorkflowRotatesAllThreeJPEGsAndFinishesWithoutRestore() async throws {
        let root = temporaryTestRoot("RotationThumbnailSuccess")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(9)
        let refreshed = try item(9, key: "new")
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: refreshed)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [9], sectionsByID: [9: section],
                                             collection: .library(.personal), itemsByID: [9: original])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.rotateThumbnails(action, direction: .clockwise) { final = progress }
        XCTAssertEqual(final?.stage, .finished)
        XCTAssertTrue(final?.failures.isEmpty == true)
        let restored = await transport.restoredUnits
        let uploadedFiles = await transport.uploadedFiles
        XCTAssertEqual(restored.count, 0)
        let uploaded = try XCTUnwrap(uploadedFiles.first)
        for data in [uploaded.sm, uploaded.m, uploaded.xl] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 3)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 4)
        }
    }

    func testAmbiguousUploadCancellationRestoresAndAdoptsAdvancedCacheKey() async throws {
        let root = temporaryTestRoot("RotationAmbiguousUpload")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(11)
        let refreshed = try item(11, key: "committed")
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: refreshed,
                                          initialItem: original, uploadCommitsThenCancels: true)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [11], sectionsByID: [11: section],
                                             collection: .library(.personal), itemsByID: [11: original])
        let store = await repository.store
        try await seedMetadataPage([original], section: section, repository: repository)
        var final: ThumbnailRotationProgress?
        for await progress in await repository.rotateThumbnails(action, direction: .clockwise) { final = progress }
        XCTAssertEqual(final?.stage, .finished)
        XCTAssertFalse(final?.failures.isEmpty == true)
        let restored = await transport.restoredUnits
        XCTAssertEqual(restored, [[111]])
        let page = try await store.metadataPage(try DayPageAddress(section: section, collection: .library(.personal)), namespace: repository.personalMetadataNamespace, currentRun: repository.runID)
        let cachedItem = try XCTUnwrap(page?.slots.first?.item)
        XCTAssertEqual(cachedItem.additional?.thumbnail?.cacheKey, "committed")
    }

    func testAmbiguousSetRegeneratingFailureRestoresDescriptorUnitAndReconciles() async throws {
        let root = temporaryTestRoot("RotationAmbiguousSet")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(12)
        let refreshed = try item(12, key: "set-committed")
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: refreshed,
                                          initialItem: original, setCommitsThenThrows: true)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        let action = SelectionRotationAction(itemIDs: [12], sectionsByID: [12: section],
                                             collection: .library(.personal), itemsByID: [12: original])
        let store = await repository.store
        try await seedMetadataPage([original], section: section, repository: repository)
        for await _ in await repository.rotateThumbnails(action, direction: .clockwise) {}
        let restored = await transport.restoredUnits
        XCTAssertEqual(restored, [[112]])
        let page = try await store.metadataPage(try DayPageAddress(section: section, collection: .library(.personal)), namespace: repository.personalMetadataNamespace, currentRun: repository.runID)
        let cachedItem = try XCTUnwrap(page?.slots.first?.item)
        XCTAssertEqual(cachedItem.additional?.thumbnail?.cacheKey, "set-committed")
    }

    /// A changed timeline refuses manual and automatic thumbnail writes before they start, as it
    /// refuses a normal rotation.
    func testThumbnailRotationRefusesAChangedTimeline() async throws {
        let root = temporaryTestRoot("RotationStaleThumbnails")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try patternedImage(width: 72, height: 108)
        let wrong = try encoded(ThumbnailOrientationMatcher.rotate(image, clockwiseQuarterTurns: -1), type: .jpeg)
        let original = try item(9, width: 72, height: 108)
        let transport = RotationTransport(thumbnails: [.sm: wrong, .m: wrong, .xl: wrong],
                                          original: try encoded(image, type: .jpeg),
                                          refreshed: try item(9, key: "new", width: 72, height: 108))
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        try await seedMetadataPage([original], section: section, repository: repository, validatedRun: repository.runID)
        var shown: TimelineSnapshot?
        for await event in await repository.timeline(collection: .library(.personal)) {
            if case .value(let snapshot, _) = event { shown = snapshot }
        }
        let current = try XCTUnwrap(shown).fingerprint
        func action(_ fingerprint: String) -> SelectionRotationAction {
            SelectionRotationAction(itemIDs: [9], sectionsByID: [9: section], collection: .library(.personal),
                                    itemsByID: [9: original], expectedTimelineFingerprint: fingerprint)
        }
        for automatic in [false, true] {
            let stream = automatic ? await repository.fixThumbnailRotations(action("captured-earlier"))
                                   : await repository.rotateThumbnails(action("captured-earlier"), direction: .clockwise)
            var final: ThumbnailRotationProgress?
            for await progress in stream { final = progress }
            XCTAssertEqual(final?.stage, .finished)
            XCTAssertEqual(final?.failures, ["The collection changed before the rotation. Try again."])
        }
        let refused = await transport.regenerationCalls
        XCTAssertTrue(refused.isEmpty)

        var final: ThumbnailRotationProgress?
        for await progress in await repository.fixThumbnailRotations(action(current)) { final = progress }
        XCTAssertEqual(final?.failures, [])
        let accepted = await transport.regenerationCalls
        XCTAssertEqual(accepted, [[9]])
    }

    /// The NAS leased another unit than the cached one: nothing is uploaded, and the restored unit
    /// is the one it named for this photo, else the cached one as after a lost response.
    func testUnexpectedRegeneratingUnitIsNotUploadedAndRestoresOnlyThePhotosUnit() async throws {
        let cases: [(units: [RegeneratingThumbnailUnit], restored: [Int64])] = [
            ([.init(itemID: 9, unitID: 209)], [209]),
            ([.init(itemID: 99, unitID: 209)], [109]),
            ([.init(unitID: 209)], [109]),
            ([], [109])
        ]
        for (units, expected) in cases {
            let root = temporaryTestRoot("RotationUnexpectedUnit")
            defer { try? FileManager.default.removeItem(at: root) }
            let original = try item(9)
            let transport = RotationTransport(thumbnail: try jpeg(), refreshed: try item(9, key: "new"))
            await transport.setRegeneratingUnits(units)
            let repository = try repository(transport, root: root)
            let action = SelectionRotationAction(itemIDs: [9], sectionsByID: [:],
                                                 collection: .library(.personal), itemsByID: [9: original])
            var final: ThumbnailRotationProgress?
            for await progress in await repository.rotateThumbnails(action, direction: .clockwise) { final = progress }
            XCTAssertEqual(final?.failures.count, 1)
            let restored = await transport.restoredUnits
            let uploaded = await transport.uploadedUnits
            XCTAssertEqual(restored, [expected], "\(units)")
            XCTAssertEqual(uploaded, [], "\(units)")
        }
    }

    func testThumbnailRecoveryIgnoresAnotherPhotosRecord() async throws {
        let root = temporaryTestRoot("RotationUnrelatedRecovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(9)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: try item(99, key: "unrelated"), failUpload: true)
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2024, month: 4, day: 3, itemCount: 1)])
        try await seedMetadataPage([original], section: section, repository: repository)
        let action = SelectionRotationAction(itemIDs: [9], sectionsByID: [9: section],
                                             collection: .library(.personal), itemsByID: [9: original])
        for await _ in await repository.rotateThumbnails(action, direction: .clockwise) {}
        let inventory = try await repository.store.metadataInventory(repository.personalMetadataNamespace)
        XCTAssertEqual(inventory.map(\.id), [9])
        XCTAssertEqual(inventory.first?.thumbnail?.cacheKey, "old")
    }

    func testSharedAutomaticRepairUploadsWithSharedScope() async throws {
        let root = temporaryTestRoot("SharedAutomaticRepair")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try patternedImage(width: 72, height: 108)
        let originalData = try encoded(image, type: .jpeg)
        let wrong = try encoded(ThumbnailOrientationMatcher.rotate(image, clockwiseQuarterTurns: -1), type: .jpeg)
        let original = try item(24, width: 72, height: 108)
        let refreshed = try item(24, key: "new", width: 72, height: 108)
        let transport = RotationTransport(thumbnails: [.sm: wrong, .m: wrong, .xl: wrong],
                                          original: originalData, refreshed: refreshed)
        let repository = try repository(transport, root: root)
        let action = SelectionRotationAction(itemIDs: [24], sectionsByID: [:],
                                             collection: .library(.shared), itemsByID: [24: original])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.fixThumbnailRotations(action) { final = progress }
        XCTAssertEqual(final?.stage, .finished)
        XCTAssertTrue(final?.failures.isEmpty == true)
        let calls = await transport.thumbnailOperationSpaces
        XCTAssertEqual(calls, [.shared, .shared])
        let uploaded = await transport.uploadedUnits
        XCTAssertEqual(uploaded, [124])
    }

    func testSharedThumbnailRotationUsesSharedScopeThroughRecovery() async throws {
        let root = temporaryTestRoot("SharedThumbnailRecovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try item(7)
        let transport = RotationTransport(thumbnail: try jpeg(), refreshed: original, failUpload: true)
        let repository = try repository(transport, root: root)
        let action = SelectionRotationAction(itemIDs: [7], sectionsByID: [:],
                                             collection: .library(.shared), itemsByID: [7: original])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.rotateThumbnails(action, direction: .clockwise) { final = progress }
        XCTAssertEqual(final?.failures.count, 1)
        let calls = await transport.thumbnailOperationSpaces
        XCTAssertEqual(calls, [.shared, .shared, .shared])
        let restored = await transport.restoredUnits
        XCTAssertEqual(restored, [[107]])
    }

    func testMatcherUsesOrientationOfServedOriginal() throws {
        let source = try patternedImage(width: 72, height: 108)
        let result = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, source, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = result as Data
        let thumbnail = try encoded(ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: 1), type: .jpeg)
        let metadata = try item(20, orientation: 6)
        let match = try ThumbnailOrientationMatcher.match(originalData: original, item: metadata,
            thumbnails: [.sm: thumbnail, .m: thumbnail, .xl: thumbnail])
        XCTAssertEqual(match.clockwiseQuarterTurns, 0)
    }

    func testAutomaticMatcherSupportsImageIOOriginalFormats() throws {
        let source = try patternedImage(width: 72, height: 108)
        let wrongThumbnail = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: -1),
            type: .jpeg
        )
        let thumbnails = Dictionary(uniqueKeysWithValues: ThumbnailSize.allCases.map {
            ($0, wrongThumbnail)
        })
        let metadata = try item(20, width: 72, height: 108)

        for type in [UTType.jpeg, .png, .tiff, .heic] {
            let original = try encoded(source, type: type)
            let match = try ThumbnailOrientationMatcher.match(
                originalData: original, item: metadata, thumbnails: thumbnails
            )
            XCTAssertEqual(match.clockwiseQuarterTurns, 1, "Failed for \(type.identifier)")
        }
    }

    func testAutomaticMatcherRequiresAllThreeRenditionsToAgree() throws {
        let source = try patternedImage(width: 72, height: 108)
        let needsRight = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: -1), type: .jpeg
        )
        let needsLeft = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: 1), type: .jpeg
        )
        let metadata = try item(21, width: 72, height: 108)

        XCTAssertThrowsError(try ThumbnailOrientationMatcher.match(
            originalData: encoded(source, type: .png), item: metadata,
            thumbnails: [.sm: needsRight, .m: needsLeft, .xl: needsRight]
        )) { error in
            guard case ThumbnailOrientationMatchError.disagreement = error else {
                return XCTFail("Expected disagreement, got \(error)")
            }
        }
    }

    func testAutomaticMatcherRejectsAmbiguousUniformImages() throws {
        let uniform = try jpeg()
        let metadata = try item(27, width: 4, height: 3)
        XCTAssertThrowsError(try ThumbnailOrientationMatcher.match(
            originalData: uniform, item: metadata,
            thumbnails: [.sm: uniform, .m: uniform, .xl: uniform]
        )) { error in
            guard case ThumbnailOrientationMatchError.ambiguous = error else {
                return XCTFail("Expected ambiguity, got \(error)")
            }
        }
    }

    func testAutomaticMatcherLeavesAlreadyCorrectRenditionsAtZero() throws {
        let source = try patternedImage(width: 72, height: 108)
        let data = try encoded(source, type: .jpeg)
        let metadata = try item(22, width: 72, height: 108)
        let match = try ThumbnailOrientationMatcher.match(
            originalData: try encoded(source, type: .tiff), item: metadata,
            thumbnails: [.sm: data, .m: data, .xl: data]
        )
        XCTAssertEqual(match.clockwiseQuarterTurns, 0)
    }

    func testAutomaticMatcherRecognizesEveryQuarterTurn() throws {
        let source = try patternedImage(width: 72, height: 108)
        let original = try encoded(source, type: .png)
        let metadata = try item(25, width: 72, height: 108)
        for correction in 0..<4 {
            let thumbnail = try encoded(
                ThumbnailOrientationMatcher.rotate(
                    source, clockwiseQuarterTurns: (4 - correction) % 4
                ),
                type: .jpeg
            )
            let match = try ThumbnailOrientationMatcher.match(
                originalData: original, item: metadata,
                thumbnails: Dictionary(uniqueKeysWithValues: ThumbnailSize.allCases.map {
                    ($0, thumbnail)
                })
            )
            XCTAssertEqual(match.clockwiseQuarterTurns, correction)
        }
    }

    func testAutomaticWorkflowDoesNotMutateWhenRenditionsDisagree() async throws {
        let root = temporaryTestRoot("RotationAutomaticDisagreement")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try patternedImage(width: 72, height: 108)
        let originalData = try encoded(source, type: .heic)
        let needsRight = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: -1), type: .jpeg
        )
        let needsLeft = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: 1), type: .jpeg
        )
        let original = try item(23, width: 72, height: 108)
        let transport = RotationTransport(
            thumbnails: [.sm: needsRight, .m: needsLeft, .xl: needsRight],
            original: originalData, refreshed: original
        )
        let repository = try repository(transport, root: root)
        let action = SelectionRotationAction(itemIDs: [23], sectionsByID: [:],
                                             collection: .library(.personal),
                                             itemsByID: [23: original])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.fixThumbnailRotations(action) { final = progress }

        XCTAssertEqual(final?.stage, .finished)
        XCTAssertEqual(final?.failures.count, 1)
        let regenerationCalls = await transport.regenerationCalls
        let uploadedFiles = await transport.uploadedFiles
        XCTAssertTrue(regenerationCalls.isEmpty)
        XCTAssertTrue(uploadedFiles.isEmpty)
    }

    func testAutomaticWorkflowDoesNotMutateAlreadyCorrectRenditions() async throws {
        let root = temporaryTestRoot("RotationAutomaticAlreadyCorrect")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try patternedImage(width: 72, height: 108)
        let originalData = try encoded(source, type: .tiff)
        let thumbnail = try encoded(source, type: .jpeg)
        let item = try item(26, width: 72, height: 108)
        let transport = RotationTransport(
            thumbnails: Dictionary(uniqueKeysWithValues: ThumbnailSize.allCases.map {
                ($0, thumbnail)
            }),
            original: originalData, refreshed: item
        )
        let repository = try repository(transport, root: root)
        let action = SelectionRotationAction(itemIDs: [26], sectionsByID: [:],
                                             collection: .library(.personal),
                                             itemsByID: [26: item])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.fixThumbnailRotations(action) { final = progress }

        let regenerationCalls = await transport.regenerationCalls
        let uploadedFiles = await transport.uploadedFiles
        XCTAssertTrue(final?.failures.isEmpty == true)
        XCTAssertEqual(final?.activity, ["Photo 26: already correct."])
        XCTAssertTrue(regenerationCalls.isEmpty)
        XCTAssertTrue(uploadedFiles.isEmpty)
    }

    func testAutomaticWorkflowUploadsOnlyAfterUnanimousMatch() async throws {
        let root = temporaryTestRoot("RotationAutomaticSuccess")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try patternedImage(width: 72, height: 108)
        let originalData = try encoded(source, type: .png)
        let wrong = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: -1), type: .jpeg
        )
        let original = try item(24, width: 72, height: 108)
        let refreshed = try item(24, key: "fixed", width: 72, height: 108)
        let transport = RotationTransport(
            thumbnails: Dictionary(uniqueKeysWithValues: ThumbnailSize.allCases.map { ($0, wrong) }),
            original: originalData, refreshed: refreshed
        )
        let repository = try repository(transport, root: root)
        let action = SelectionRotationAction(itemIDs: [24], sectionsByID: [:],
                                             collection: .library(.personal),
                                             itemsByID: [24: original])
        var final: ThumbnailRotationProgress?
        for await progress in await repository.fixThumbnailRotations(action) { final = progress }

        XCTAssertTrue(final?.failures.isEmpty == true)
        let regenerationCalls = await transport.regenerationCalls
        let uploadedFiles = await transport.uploadedFiles
        XCTAssertEqual(regenerationCalls, [[24]])
        let uploaded = try XCTUnwrap(uploadedFiles.first)
        for data in [uploaded.sm, uploaded.m, uploaded.xl] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = try XCTUnwrap(
                CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            )
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 72)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 108)
        }
    }

    func testAutomaticWorkflowReportsWeightedTransferProgressAndSuccessfulActivity() async throws {
        let root = temporaryTestRoot("RotationAutomaticProgress")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try patternedImage(width: 72, height: 108)
        let wrong = try encoded(
            ThumbnailOrientationMatcher.rotate(source, clockwiseQuarterTurns: -1), type: .jpeg
        )
        let original = try item(28, width: 72, height: 108)
        let transport = RotationTransport(
            thumbnails: Dictionary(uniqueKeysWithValues: ThumbnailSize.allCases.map { ($0, wrong) }),
            original: try encoded(source, type: .heic),
            refreshed: try item(28, key: "fixed", width: 72, height: 108)
        )
        let repository = try repository(transport, root: root)
        let action = SelectionRotationAction(itemIDs: [28], sectionsByID: [:],
                                             collection: .library(.personal),
                                             itemsByID: [28: original])
        var updates: [ThumbnailRotationProgress] = []
        for await progress in await repository.fixThumbnailRotations(action) {
            updates.append(progress)
        }

        let expectedHalfwayThroughOriginal = 0.5 * Double(1_210_000 + 2_500_000) / 6_210_000
        XCTAssertTrue(updates.contains {
            abs($0.itemProgress - expectedHalfwayThroughOriginal) < 0.001
                && $0.detail == "Downloading full photo"
        })
        XCTAssertTrue(updates.contains { $0.detail == "Downloading small thumbnail" })
        XCTAssertTrue(updates.contains { $0.detail == "Downloading medium thumbnail" })
        XCTAssertTrue(updates.contains { $0.detail == "Downloading large thumbnail" })
        XCTAssertTrue(updates.contains { abs($0.itemProgress - (5.0 / 6.0)) < 0.001 })
        let activity = try XCTUnwrap(updates.last?.activity).joined(separator: "\n")
        XCTAssertEqual(activity, "Photo 28: applied 90° right.")
    }

    private func jpeg() throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func patternedImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.08, green: 0.12, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.15, blue: 0.08, alpha: 1))
        context.fill(CGRect(x: 3, y: 5, width: width / 3, height: height / 4))
        context.setFillColor(CGColor(red: 0.1, green: 0.8, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: width / 2, y: height / 3,
                            width: width / 2 - 7, height: height / 5))
        context.setFillColor(CGColor(red: 0.2, green: 0.35, blue: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: width / 5, y: height * 2 / 3,
                                       width: width / 2, height: height / 4))
        return try XCTUnwrap(context.makeImage())
    }

    private func encoded(_ image: CGImage, type: UTType) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, type.identifier as CFString, 1, nil
        ), "ImageIO cannot encode \(type.identifier) on this system")
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.92,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

private actor RotationTransport: TestPhotosTransport {
    let thumbnailData: Data
    let thumbnails: [ThumbnailSize: Data]
    let originalData: Data
    let refreshed: PhotoItem
    let failUpload: Bool
    let failRotate: Bool
    let uploadCommitsThenCancels: Bool
    let setCommitsThenThrows: Bool
    var currentItem: PhotoItem
    var rotateCalls: [([Int64], PhotoRotationDirection)] = []
    var regenerationCalls: [[Int64]] = []
    var thumbnailOperationSpaces: [PhotoSpace] = []
    var restoredUnits: [[Int64]] = []
    var uploadedUnits: [Int64] = []
    var uploadedFiles: [ConvertedThumbnailFiles] = []
    let timelineSnapshot: TimelineSnapshot?
    let pageItems: [PhotoItem]

    init(thumbnail: Data, refreshed: PhotoItem, failUpload: Bool = false, failRotate: Bool = false,
         initialItem: PhotoItem? = nil, uploadCommitsThenCancels: Bool = false,
         setCommitsThenThrows: Bool = false, timelineSnapshot: TimelineSnapshot? = nil,
         pageItems: [PhotoItem] = []) {
        thumbnailData = thumbnail
        thumbnails = Dictionary(uniqueKeysWithValues: ThumbnailSize.allCases.map { ($0, thumbnail) })
        originalData = thumbnail
        self.refreshed = refreshed
        self.failUpload = failUpload
        self.failRotate = failRotate
        self.currentItem = initialItem ?? refreshed
        self.uploadCommitsThenCancels = uploadCommitsThenCancels
        self.setCommitsThenThrows = setCommitsThenThrows
        self.timelineSnapshot = timelineSnapshot
        self.pageItems = pageItems
    }

    init(thumbnails: [ThumbnailSize: Data], original: Data, refreshed: PhotoItem) {
        self.thumbnails = thumbnails
        thumbnailData = thumbnails[.m] ?? Data()
        originalData = original
        self.refreshed = refreshed
        failUpload = false
        failRotate = false
        currentItem = refreshed
        uploadCommitsThenCancels = false
        setCommitsThenThrows = false
        timelineSnapshot = nil
        pageItems = []
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        guard let timelineSnapshot else { throw TestFailure("Unexpected timeline request") }
        return try fixtureDayCatalog(timelineSnapshot, initial: initial)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {

        return try fixtureBatch(pageItems, request: request, fields: fields)
    }

    private var rotateBlocked = false
    private var rotateWaiters: [CheckedContinuation<Void, Never>] = []
    private var rotateStartWaiters: [CheckedContinuation<Void, Never>] = []
    func blockRotate() { rotateBlocked = true }
    func releaseRotate() {
        rotateBlocked = false
        let waiters = rotateWaiters
        rotateWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    func waitUntilRotateRequested() async {
        if !rotateCalls.isEmpty { return }
        await withCheckedContinuation { rotateStartWaiters.append($0) }
    }

    func rotate(itemIDs: [Int64], direction: PhotoRotationDirection, space: PhotoSpace) async throws {
        rotateCalls.append((itemIDs, direction))
        let started = rotateStartWaiters
        rotateStartWaiters.removeAll()
        for waiter in started { waiter.resume() }
        if rotateBlocked { await withCheckedContinuation { rotateWaiters.append($0) } }
        if failRotate { throw TestFailure("rotation failed") }
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { [currentItem] }
    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, space: PhotoSpace) async throws -> Data {
        guard let data = thumbnails[size] else { throw SynologyAPIError.invalidResponse }
        return data
    }
    private var regeneratingUnits: [RegeneratingThumbnailUnit]?
    func setRegeneratingUnits(_ units: [RegeneratingThumbnailUnit]) { regeneratingUnits = units }
    func setRegenerating(itemIDs: [Int64], space: PhotoSpace) async throws -> [RegeneratingThumbnailUnit] {
        thumbnailOperationSpaces.append(space)
        regenerationCalls.append(itemIDs)
        if setCommitsThenThrows {
            currentItem = refreshed
            throw TestFailure("set response lost")
        }
        if let regeneratingUnits { return regeneratingUnits }
        return [RegeneratingThumbnailUnit(itemID: itemIDs.first, unitID: (itemIDs.first ?? 0) + 100)]
    }
    func restoreFromRegenerating(unitIDs: [Int64], space: PhotoSpace) async throws { thumbnailOperationSpaces.append(space); restoredUnits.append(unitIDs) }
    func uploadConvertedThumbnails(unitID: Int64, files: ConvertedThumbnailFiles) async throws {
        uploadedUnits.append(unitID)
        uploadedFiles.append(files)
        if uploadCommitsThenCancels {
            currentItem = refreshed
            throw CancellationError()
        }
        if failUpload { throw TestFailure("upload failed") }
    }
    func uploadConvertedThumbnails(
        unitID: Int64, files: ConvertedThumbnailFiles, space: PhotoSpace,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        thumbnailOperationSpaces.append(space)
        progress(TransferProgress(completedBytes: 50, totalBytes: 100))
        try await uploadConvertedThumbnails(unitID: unitID, files: files)
        progress(TransferProgress(completedBytes: 100, totalBytes: 100))
    }
    func fullImage(_ resource: FullImageResource, etag: String?,
                   lastModified: String?) async throws -> MediaResponse {
        MediaResponse(data: originalData, etag: nil, lastModified: nil)
    }
    func fullImage(
        _ resource: FullImageResource, etag: String?, lastModified: String?,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> MediaResponse {
        progress(TransferProgress(completedBytes: 2_500_000, totalBytes: 5_000_000))
        let response = try await fullImage(resource, etag: etag, lastModified: lastModified)
        progress(TransferProgress(completedBytes: 5_000_000, totalBytes: 5_000_000))
        return response
    }
}
