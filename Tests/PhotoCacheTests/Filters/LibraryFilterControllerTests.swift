import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

final class LibraryFilterControllerTests: XCTestCase {
    func testDemandReadsWaitForNetworkPermission() async throws {
        let root = temporaryTestRoot("FilterNetworkPermission")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = sections(6)
        let snapshot = TimelineSnapshot(sections: source)
        var pages: [Int: [PhotoItem]] = [:]
        for index in source.indices {
            pages[index] = [try item(Int64(index + 1), day: 1_713_571_200 - Int64(index * 86_400), camera: "Match")]
        }
        let transport = ScannerTransport(snapshot: snapshot, pages: pages)
        let controller = LibraryFilterController(repository: try repository(transport: transport, root: root), snapshot: snapshot,
                                                 sourceCollection: .library(.personal), networkAllowed: false)
        _ = await controller.apply(LibraryFilter(cameras: ["Match"]))
        await controller.indexCachedPages()
        await controller.loadInitialBatch()
        try await Task.sleep(for: .milliseconds(200))
        let idle = await transport.requestCount()
        XCTAssertEqual(idle, 0)
        await controller.setNetworkAllowed(true)
        let finished = await waitUntil { (await controller.currentEvent()).progress.verified == 6 }
        XCTAssertTrue(finished)
        await controller.shutdown()
    }

    private func stackedFilter() -> LibraryFilter {
        var filter = LibraryFilter()
        filter.stacking = StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .processed)
        return filter
    }

    /// One photo a day, read through a transport that starts out holding its reads.
    private func heldDays(_ count: Int, root: URL, networkAllowed: Bool = false) throws -> (LibraryFilterController, ScannerTransport) {
        let snapshot = TimelineSnapshot(sections: sections(count))
        var pages: [Int: [PhotoItem]] = [:]
        for index in 0..<count {
            pages[index] = [try item(Int64(index + 1), day: 1_713_571_200 - Int64(index * 86_400), camera: "Match")]
        }
        let transport = ScannerTransport(snapshot: snapshot, pages: pages, holdsReads: true)
        return (LibraryFilterController(repository: try repository(transport: transport, root: root), snapshot: snapshot,
                                        sourceCollection: .library(.personal), networkAllowed: networkAllowed), transport)
    }

    private func waitForScanToStop(_ controller: LibraryFilterController) async {
        let stopped = await waitUntil { (await controller.currentEvent()).progress.state != .running }
        XCTAssertTrue(stopped)
    }

    func testScanPausesWhenTheSourceLosesVerificationAndResumes() async throws {
        let root = temporaryTestRoot("FilterPause")
        defer { try? FileManager.default.removeItem(at: root) }
        let (controller, transport) = try heldDays(72, root: root)
        _ = await controller.apply(stackedFilter())
        await controller.indexCachedPages()
        await controller.setNetworkAllowed(true)
        let reading = await waitUntil { await transport.requestCount() > 0 }
        XCTAssertTrue(reading)

        await controller.setNetworkAllowed(false)
        await transport.setHoldsReads(false)
        await waitForScanToStop(controller)
        let firstGroup = await transport.calledOffsets()
        XCTAssertEqual(firstGroup, Set(0..<64), "only the group being read finishes")

        await controller.setNetworkAllowed(true)
        let finished = await waitUntil { (await controller.currentEvent()).progress.verified == 72 }
        XCTAssertTrue(finished, "the queued days resume by themselves")
        let calls = await transport.totalCalls()
        XCTAssertEqual(calls, 72, "no day is read twice")
        await controller.shutdown()
    }

    func testReadsThatFailWhileNotAllowedAreReadOnceMore() async throws {
        let root = temporaryTestRoot("FilterInterruptedReads")
        defer { try? FileManager.default.removeItem(at: root) }
        let (controller, transport) = try heldDays(3, root: root)
        await controller.indexCachedPages()
        await controller.loadInitialBatch()
        for failed in [0, 3] {
            await transport.setHoldsReads(true)
            let requests = await transport.requestCount()
            await controller.setNetworkAllowed(true)
            let reading = await waitUntil { await transport.requestCount() > requests }
            XCTAssertTrue(reading)
            await controller.setNetworkAllowed(false)
            await transport.setFailsReads(true)
            await transport.setHoldsReads(false)
            await waitForScanToStop(controller)
            let progress = await controller.currentEvent().progress
            XCTAssertEqual(progress.failed, failed, "only a repeated interruption counts as a failure")
        }
        await transport.setFailsReads(false)
        await controller.setNetworkAllowed(true)
        await controller.retryFailed()
        let finished = await waitUntil { (await controller.currentEvent()).progress.verified == 3 }
        XCTAssertTrue(finished)
        await controller.shutdown()
    }

    func testScrollingMovesQueuedNearbyDaysToTheFront() async throws {
        let root = temporaryTestRoot("FilterPromotion")
        defer { try? FileManager.default.removeItem(at: root) }
        let (controller, transport) = try heldDays(82, root: root)
        await controller.ingest(sectionIndex: 70, items: [try item(71, day: 1_713_571_200 - 70 * 86_400, camera: "Match")], verified: true)
        _ = await controller.apply(stackedFilter())
        await controller.indexCachedPages()
        await controller.demandVisibleResultSections([0], direction: .older, userScrollGeneration: 1)
        await controller.setNetworkAllowed(true)
        let reading = await waitUntil { await transport.requestCount() > 0 }
        XCTAssertTrue(reading)
        await controller.setNetworkAllowed(false)
        await transport.setHoldsReads(false)
        await waitForScanToStop(controller)
        let firstGroup = await transport.calledOffsets()
        XCTAssertEqual(firstGroup, Set(0..<56).union(71...78), "the eight nearest days come first")

        await controller.setNetworkAllowed(true)
        let finished = await waitUntil { (await controller.currentEvent()).progress.verified == 82 }
        XCTAssertTrue(finished)
        for index in 71...81 {
            let calls = await transport.callCount(offset: index)
            XCTAssertEqual(calls, 1, "a promoted day is read once")
        }
        await controller.shutdown()
    }

    func testReplacingTheFilterKeepsTheSameEdgeDemand() async throws {
        let root = temporaryTestRoot("FilterReplacedDemand")
        defer { try? FileManager.default.removeItem(at: root) }
        let (controller, transport) = try heldDays(6, root: root)
        await transport.setHoldsReads(false)
        await controller.ingest(sectionIndex: 0, items: [try item(1, day: 1_713_571_200, camera: "Match")], verified: true)
        await controller.indexCachedPages()
        for filter in [LibraryFilter(cameras: ["Match"]), LibraryFilter(extensions: ["JPG"])] {
            let registration = await controller.apply(filter)
            XCTAssertEqual(registration.referencesBySection.flatMap { $0 }.map(\.itemID), [1])
            await controller.demandVisibleResultSections([0], direction: .older, userScrollGeneration: 1)
        }
        await controller.setNetworkAllowed(true)
        let finished = await waitUntil { (await controller.currentEvent()).progress.verified == 6 }
        XCTAssertTrue(finished)
        await controller.shutdown()
    }

    private func item(_ id: Int64, day: Int64, camera: String) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(id),"filename":"\(id).JPG","time":\(day),"type":"photo",
         "additional":{"resolution":{"width":4000,"height":3000},"exif":{"camera":"\(camera)"}}}
        """.utf8))
    }

    private func sections(_ count: Int) -> [TimelineSection] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return (0..<count).map { index in
            let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(1_713_571_200 - index * 86_400)))
            return TimelineSection(offset: 0, limit: 1,
                list: [TimelineDay(year: parts.year!, month: parts.month!, day: parts.day!, itemCount: 1)])
        }
    }

    private func repository(transport: ScannerTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "filter", password: "pw"),
                                   cacheRoot: root, transport: transport)
    }

    func testPersistentFailureSettlesAndRetriesOnlyExplicitly() async throws {
        let root = temporaryTestRoot("FilterFailure")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: sections(1))
        let transport = ScannerTransport(snapshot: snapshot, pages: [:], persistentFailures: [0])
        let controller = LibraryFilterController(repository: try repository(transport: transport, root: root),
                                                 snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.loadInitialBatch()
        let firstSettled = await waitUntil { await transport.callCount(offset: 0) == 1 }
        XCTAssertTrue(firstSettled)
        try await Task.sleep(for: .milliseconds(80))
        let firstCount = await transport.callCount(offset: 0)
        XCTAssertEqual(firstCount, 1, "a failed section must not spin")

        await controller.retryFailed()
        let retrySettled = await waitUntil { await transport.callCount(offset: 0) == 2 }
        XCTAssertTrue(retrySettled)
        try await Task.sleep(for: .milliseconds(80))
        let retryCount = await transport.callCount(offset: 0)
        XCTAssertEqual(retryCount, 2, "one explicit retry admits one new request")
    }

    func testCacheDiscoveryFindsSparseCurrentTimelinePagesWithoutTransport() async throws {
        let root = temporaryTestRoot("FilterSparseCacheDiscovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceSections = sections(6)
        let snapshot = TimelineSnapshot(sections: sourceSections)
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let repository = try repository(transport: transport, root: root)
        try await seedMetadataCatalog(snapshot, repository: repository)
        for index in [0, 3, 5] {
            let cached = try item(Int64(index + 1),
                                  day: 1_713_571_200 - Int64(index * 86_400),
                                  camera: "DSC-HX60")
            try await seedMetadataPage([cached], section: sourceSections[index], repository: repository)

        }
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))

        let initial = await controller.apply(LibraryFilter(cameras: ["DSC-HX60"]))
        XCTAssertTrue(initial.referencesBySection.isEmpty, "Apply must not wait for cache discovery")
        await controller.indexCachedPages()
        let event = await controller.currentEvent()
        XCTAssertEqual(event.registration?.referencesBySection.flatMap { $0 }.map(\.itemID), [1, 4, 6])
        XCTAssertEqual(event.catalog.cameras, ["DSC-HX60"])
        let calls = await transport.totalCalls()
        XCTAssertEqual(calls, 0)
    }

    func testFilenameSearchFindsCachedPagesWithoutTransport() async throws {
        let root = temporaryTestRoot("FilterFilenameSearch")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceSections = sections(4)
        let snapshot = TimelineSnapshot(sections: sourceSections)
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let repository = try repository(transport: transport, root: root)
        try await seedMetadataCatalog(snapshot, repository: repository)
        for index in 0..<4 {
            let cached = try item(Int64(index + 10), day: 1_713_571_200 - Int64(index * 86_400), camera: "A")
            try await seedMetadataPage([cached], section: sourceSections[index], repository: repository)
        }
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        _ = await controller.apply(LibraryFilter(filename: .init(#"^1[13]\.jpg$"#, mode: .regularExpression)))
        await controller.indexCachedPages()
        let event = await controller.currentEvent()
        XCTAssertEqual(event.registration?.referencesBySection.flatMap { $0 }.map(\.itemID), [11, 13])
        let calls = await transport.totalCalls()
        XCTAssertEqual(calls, 0)
    }

    func testOptionCatalogPersistsAndPartialDiscoveryKeepsCachedChoices() async throws {
        let root = temporaryTestRoot("FilterOptionsPersist")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceSections = sections(2)
        let snapshot = TimelineSnapshot(sections: sourceSections)
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let first = try repository(transport: transport, root: root)
        try await seedMetadataPage([item(1, day: 1_713_571_200, camera: "First Camera")],
                                   section: sourceSections[0], repository: first)
        let warm = LibraryFilterController(repository: first, snapshot: snapshot, sourceCollection: .library(.personal))
        await warm.indexCachedPages()
        await warm.shutdown()

        let reopened = try repository(transport: transport, root: root)
        try await seedMetadataPage([item(2, day: 1_713_484_800, camera: "Second Camera")],
                                   section: sourceSections[1], repository: reopened)
        let controller = LibraryFilterController(repository: reopened, snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.indexCachedPages()
        let event = await controller.currentEvent()
        XCTAssertEqual(Set(event.catalog.cameras), ["First Camera", "Second Camera"])
        let saved = try await reopened.loadFilterOptionCatalog(for: .library(.personal)).0
        XCTAssertEqual(Set(saved?.cameras ?? []), ["First Camera", "Second Camera"])
        await controller.shutdown()
    }

    func testStoredOptionsAppearWhileCachedPageDiscoveryIsRunning() async throws {
        let root = temporaryTestRoot("FilterOptionsEarly")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: sections(15))
        let repository = try repository(transport: ScannerTransport(snapshot: snapshot, pages: [:]), root: root)
        var stored = LibraryFilterCatalog(); stored.cameras = ["Saved Camera"]
        let admission = try await repository.loadFilterOptionCatalog(for: .favorites(.personal)).1
        try await repository.storeFilterOptionCatalog(stored, for: .favorites(.personal), originalAdmission: admission)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .favorites(.personal))
        let events = await controller.observe()
        let box = FilterEventBox()
        let observer = Task {
            for await event in events { await box.record(event) }
        }
        await controller.indexCachedPages()
        let found = await waitUntil { await box.sawCameraWhileDiscovering("Saved Camera") }
        XCTAssertTrue(found)
        observer.cancel()
        await controller.shutdown()
    }

    func testIncompleteDiscoveryRetainsStoredOptionsAndResetDiscardsThem() async throws {
        let root = temporaryTestRoot("FilterOptionsSparse")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: sections(2))
        let repository = try repository(transport: ScannerTransport(snapshot: snapshot, pages: [:]), root: root)
        var stored = LibraryFilterCatalog()
        stored.cameras = ["Older Camera"]
        stored.lenses = ["Old Lens"]
        let admission = try await repository.loadFilterOptionCatalog(for: .library(.personal)).1
        try await repository.storeFilterOptionCatalog(stored, for: .library(.personal), originalAdmission: admission)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.indexCachedPages()
        let event = await controller.currentEvent()
        XCTAssertEqual(event.catalog.cameras, ["Older Camera"])
        XCTAssertEqual(event.catalog.lenses, ["Old Lens"])
        let other = try await repository.loadFilterOptionCatalog(for: .favorites(.personal)).0
        XCTAssertNil(other)
        try await repository.clearMetadataCache()
        let afterReset = try await repository.loadFilterOptionCatalog(for: .library(.personal)).0
        XCTAssertNil(afterReset)
        do {
            try await repository.storeFilterOptionCatalog(stored, for: .library(.personal), originalAdmission: admission)
            XCTFail("A pre-reset discovery must not restore deleted options")
        } catch MetadataAdmissionError.superseded { }
        await controller.shutdown()
    }

    func testLaterPageUpdatesArePersisted() async throws {
        let root = temporaryTestRoot("FilterOptionsLater")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: sections(2))
        let repository = try repository(transport: ScannerTransport(snapshot: snapshot, pages: [:]), root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.indexCachedPages()
        await controller.ingest(sectionIndex: 0, items: [try item(1, day: 1_713_571_200, camera: "Later Camera")], verified: true)
        let saved = await waitUntil {
            (try? await repository.loadFilterOptionCatalog(for: .library(.personal)).0?.cameras) == ["Later Camera"]
        }
        XCTAssertTrue(saved)
        await controller.shutdown()
    }

    func testCompleteDiscoveryReplacesObsoleteCachedOptions() async throws {
        let root = temporaryTestRoot("FilterOptionsComplete")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = sections(1)[0]
        let snapshot = TimelineSnapshot(sections: [section])
        let repository = try repository(transport: ScannerTransport(snapshot: snapshot, pages: [:]), root: root)
        try await seedMetadataPage([item(1, day: 1_713_571_200, camera: "Current Camera")], section: section, repository: repository)
        var stored = LibraryFilterCatalog(); stored.cameras = ["Old Camera"]
        let admission = try await repository.loadFilterOptionCatalog(for: .library(.personal)).1
        try await repository.storeFilterOptionCatalog(stored, for: .library(.personal), originalAdmission: admission)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.indexCachedPages()
        let event = await controller.currentEvent()
        XCTAssertEqual(event.catalog.cameras, ["Current Camera"])
        let saved = try await repository.loadFilterOptionCatalog(for: .library(.personal)).0
        XCTAssertEqual(saved?.cameras, ["Current Camera"])
        await controller.shutdown()
    }

    func testCollectionFiltersUseOnlyTheirSourceMembership() async throws {
        let root = temporaryTestRoot("FilterCollectionSources")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = sections(1)[0]
        let snapshot = TimelineSnapshot(sections: [section])
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let repository = try repository(transport: transport, root: root)
        let sources: [PhotoCollectionDescriptor] = [.library(.personal), .favorites(.personal), .album(42)]
        for (offset, source) in sources.enumerated() {
            try await seedMetadataPage([item(Int64(offset + 1), day: 1_713_571_200, camera: "Shared")],
                                       section: section, repository: repository, collection: source)
        }
        for (offset, source) in sources.enumerated() {
            let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: source)
            await controller.indexCachedPages()
            let registration = await controller.apply(LibraryFilter(cameras: ["Shared"]))
            XCTAssertEqual(registration.referencesBySection.flatMap { $0 }.map(\.itemID), [Int64(offset + 1)])
            XCTAssertEqual(registration.sourceCollection, source)
            await controller.shutdown()
        }
    }

    func testPageNotificationsAreScopedByCollection() async throws {
        let root = temporaryTestRoot("FilterCollectionHints")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = sections(1)[0]
        let snapshot = TimelineSnapshot(sections: [section])
        let repository = try repository(transport: ScannerTransport(snapshot: snapshot, pages: [:]), root: root)
        let personal = await repository.observeCollectionPages(collection: .library(.personal), sections: [section])
        let album = await repository.observeCollectionPages(collection: .album(42), sections: [section])
        let namespace = repository.namespace
        let key = try XCTUnwrap(CacheKey.page(scope: .album(42), namespace: namespace, section: section, collection: .album(42)))
        await repository.publishCollectionPage(key: key)
        let personalChanges = await repository.takeCollectionPageChanges(personal.id)
        let albumChanges = await repository.takeCollectionPageChanges(album.id)
        XCTAssertTrue(personalChanges.isEmpty)
        XCTAssertEqual(albumChanges, [section])
        await repository.removeCollectionPageObserver(personal.id)
        await repository.removeCollectionPageObserver(album.id)
    }

    func testSourceInvalidationWithdrawsMembershipAuthority() async throws {
        let root = temporaryTestRoot("FilterSourceInvalidation")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: sections(1))
        let transport = ScannerTransport(snapshot: snapshot, pages: [:], persistentFailures: [0])
        let repository = try repository(transport: transport, root: root)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .favorites(.personal))
        await controller.indexCachedPages()
        await controller.ingest(sectionIndex: 0, items: [try item(1, day: 1_713_571_200, camera: "A")], verified: true)
        _ = await controller.apply(LibraryFilter(cameras: ["A"]))
        await repository.publishMetadataInvalidation(collection: .favorites(.personal))
        let withdrawn = await waitUntil {
            await controller.currentEvent().registration?.referencesBySection.first?.first?.sourceVerified == false
        }
        XCTAssertTrue(withdrawn)
        await controller.shutdown()
    }

    func testCacheDiscoveryIgnoresPageOutsideCurrentTimeline() async throws {
        let root = temporaryTestRoot("FilterObsoleteCache")
        defer { try? FileManager.default.removeItem(at: root) }
        let current = sections(2)
        let obsolete = TimelineSection(offset: 0, limit: 1,
            list: [TimelineDay(year: 2020, month: 1, day: 1, itemCount: 1)])
        let snapshot = TimelineSnapshot(sections: current)
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let repository = try repository(transport: transport, root: root)
        let cached = try item(99, day: 1_577_836_800, camera: "Obsolete")
        try await seedMetadataPage([cached], section: obsolete, repository: repository)


        let registration = await LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
            .apply(LibraryFilter(cameras: ["Obsolete"]))

        XCTAssertTrue(registration.referencesBySection.flatMap { $0 }.isEmpty)
        let calls = await transport.totalCalls()
        XCTAssertEqual(calls, 0)
    }

    func testCacheDiscoveryOfManyPagesUsesNoTransport() async throws {
        let root = temporaryTestRoot("FilterManyCachedPages")
        defer { try? FileManager.default.removeItem(at: root) }
        let all = sections(300)
        let snapshot = TimelineSnapshot(sections: all)
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let repository = try repository(transport: transport, root: root)
        let pages = try all.enumerated().map { index, section in
            let day = try CaptureDay(year: section.list[0].year, month: section.list[0].month, day: section.list[0].day)
            return (items: [try item(Int64(index + 1), day: day.startTime, camera: index % 2 == 0 ? "Even" : "Odd")], section: section)
        }
        try await seedMetadataPages(pages, repository: repository)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.indexCachedPages()
        let matched = await controller.apply(LibraryFilter(cameras: ["Even"]))
        XCTAssertEqual(matched.referencesBySection.flatMap { $0 }.count, 150)
        let calls = await transport.totalCalls()
        XCTAssertEqual(calls, 0)
        await controller.shutdown()
    }

    func testLateProvisionalCannotReplaceVerifiedRecords() async throws {
        let root = temporaryTestRoot("FilterVerifiedPrecedence")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: sections(1))
        let transport = ScannerTransport(snapshot: snapshot, pages: [:])
        let controller = LibraryFilterController(
            repository: try repository(transport: transport, root: root), snapshot: snapshot, sourceCollection: .library(.personal)
        )
        let verified = try item(1, day: 1_713_571_200, camera: "Current")
        let stale = try item(1, day: 1_713_571_200, camera: "Stale")
        await controller.ingest(sectionIndex: 0, items: [verified], verified: true)
        await controller.ingest(sectionIndex: 0, items: [stale], verified: false)

        let current = await controller.apply(LibraryFilter(cameras: ["Current"]))
        XCTAssertEqual(current.referencesBySection.flatMap { $0 }.map(\.itemID), [1])
        let staleResult = await controller.apply(LibraryFilter(cameras: ["Stale"]))
        XCTAssertTrue(staleResult.referencesBySection.flatMap { $0 }.isEmpty)
    }

    func testDirectionalDemandIsBoundedAndUsesVisibleSourceAnchor() async throws {
        let root = temporaryTestRoot("FilterDirectionalDemand")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceSections = sections(20)
        let snapshot = TimelineSnapshot(sections: sourceSections)
        var pages: [Int: [PhotoItem]] = [:]
        for index in sourceSections.indices {
            pages[index] = [try item(Int64(index + 1), day: 1_713_571_200 - Int64(index * 86_400), camera: "Other")]
        }
        let transport = ScannerTransport(snapshot: snapshot, pages: pages, delay: .milliseconds(10))
        let sourceRepository = try repository(transport: transport, root: root)
        for await _ in await sourceRepository.timeline(collection: .library(.personal)) {}
        let controller = LibraryFilterController(repository: sourceRepository, snapshot: snapshot, sourceCollection: .library(.personal))
        let anchor = try item(11, day: 1_713_571_200 - 10 * 86_400, camera: "Anchor")
        await controller.ingest(sectionIndex: 10, items: [anchor], verified: true)
        _ = await controller.apply(LibraryFilter(cameras: ["Anchor"]))

        await controller.demandVisibleResultSections([0], direction: .older, userScrollGeneration: 1)
        let loadedOlder = await waitUntil { await transport.totalCalls() == 8 }
        XCTAssertTrue(loadedOlder)
        let olderOffsets = await transport.calledOffsets()
        XCTAssertEqual(olderOffsets, Set(11...18))
        await controller.demandVisibleResultSections([0], direction: .newer, userScrollGeneration: 2)
        let loadedNewer = await waitUntil { await transport.totalCalls() == 16 }
        XCTAssertTrue(loadedNewer)
        let allOffsets = await transport.calledOffsets()
        let maximum = await transport.maximumConcurrentReads()
        XCTAssertEqual(allOffsets, Set(2...9).union(11...18))
        XCTAssertLessThanOrEqual(maximum, 2)
    }

    func testFailedSectionDoesNotBlockLoadingOlderUnseenSections() async throws {
        let root = temporaryTestRoot("FilterFailureProgress")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceSections = sections(10)
        var pages: [Int: [PhotoItem]] = [:]
        for index in sourceSections.indices {
            pages[index] = [try item(Int64(index + 1),
                                     day: 1_713_571_200 - Int64(index * 86_400),
                                     camera: "C\(index)")]
        }
        let snapshot = TimelineSnapshot(sections: sourceSections)
        let transport = ScannerTransport(snapshot: snapshot, pages: pages,
                                         persistentFailures: [0])
        let controller = LibraryFilterController(
            repository: try repository(transport: transport, root: root),
            snapshot: snapshot, sourceCollection: .library(.personal)
        )

        await controller.loadInitialBatch()
        let firstBatchLoaded = await waitUntil { await transport.totalCalls() == 8 }
        XCTAssertTrue(firstBatchLoaded)
        await controller.loadInitialBatch()
        let secondBatchLoaded = await waitUntil { await transport.totalCalls() == 10 }
        XCTAssertTrue(secondBatchLoaded)
        let failedCalls = await transport.callCount(offset: 0)
        XCTAssertEqual(failedCalls, 1,
                       "tail loading must not implicitly retry the failed section")
    }

    func testCachedProvisionalIsReplacedByVerifiedCatalog() async throws {
        let root = temporaryTestRoot("FilterReplacement")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = sections(1)[0]
        let cached = try item(1, day: 1_713_571_200, camera: "Cached Camera")
        let current = try item(1, day: 1_713_571_200, camera: "Current Camera")
        let snapshot = TimelineSnapshot(sections: [section])
        let repository = try repository(transport: ScannerTransport(snapshot: snapshot, pages: [0: [current]]), root: root)
        try await seedMetadataPage([cached], section: section, repository: repository)

        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        let box = FilterEventBox()
        let observation = Task {
            for await event in await controller.observe() { await box.record(event) }
        }
        await controller.indexCachedPages()
        await controller.loadInitialBatch()
        let replaced = await waitUntil { await box.verified == 1 }
        XCTAssertTrue(replaced)
        // Options follow within the publish interval.
        let published = await waitUntil { await box.latestCatalog() == ["Current Camera"] }
        observation.cancel()
        let sawCached = await box.sawCamera("Cached Camera")
        XCTAssertTrue(sawCached)
        XCTAssertTrue(published)
    }

    func testBurstOfPagesRebuildsOptionsOnceAndPublishesTheLatest() async throws {
        let root = temporaryTestRoot("FilterCatalogBurst")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = sections(20)
        let snapshot = TimelineSnapshot(sections: source)
        let controller = LibraryFilterController(repository: try repository(transport: ScannerTransport(snapshot: snapshot, pages: [:]), root: root),
                                                 snapshot: snapshot, sourceCollection: .library(.personal))
        let box = FilterEventBox()
        let observation = Task {
            for await event in await controller.observe() { await box.record(event) }
        }
        let cameras = source.indices.map { "Camera \($0)" }
        for index in source.indices {
            let day = 1_713_571_200 - Int64(index * 86_400)
            await controller.ingest(sectionIndex: index, items: [try item(Int64(index + 1), day: day, camera: cameras[index])], verified: true)
        }
        let published = await waitUntil { Set(await box.latestCatalog()) == Set(cameras) }
        observation.cancel()
        XCTAssertTrue(published, "The last pages' options are published once the interval ends")
        let distinct = await box.distinctCatalogCount()
        XCTAssertLessThanOrEqual(distinct, 3, "Options are rebuilt at most once per interval, not for every page")
    }

    func testVideoOnlyFilterPublishesMatchingResultAndCameraCatalog() async throws {
        let root = temporaryTestRoot("FilterVideoOnly")
        defer { try? FileManager.default.removeItem(at: root) }
        let section = TimelineSection(offset: 0, limit: 2,
            list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 2)])
        let photo = try item(1, day: 1_713_571_200, camera: "Photo Camera")
        let video = try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":2,"filename":"clip.MOV","time":1713571200,"type":"video",
         "additional":{"resolution":{"width":1920,"height":1080},
         "exif":{"camera":"Video Camera"}}}
        """.utf8))
        let snapshot = TimelineSnapshot(sections: [section])
        let transport = ScannerTransport(snapshot: snapshot, pages: [0: [photo, video]])
        let controller = LibraryFilterController(
            repository: try repository(transport: transport, root: root),
            snapshot: snapshot, sourceCollection: .library(.personal)
        )
        let box = FilterEventBox()
        let observation = Task {
            for await event in await controller.observe() { await box.record(event) }
        }
        await controller.ingest(sectionIndex: 0, items: [photo, video], verified: true)
        let registration = await controller.apply(LibraryFilter(mediaKinds: [.video]))

        XCTAssertEqual(registration.referencesBySection.flatMap { $0 }.map(\.itemID), [2])
        let published = await waitUntil { Set(await box.latestCatalog()) == ["Photo Camera", "Video Camera"] }
        observation.cancel()
        XCTAssertTrue(published, "The camera catalog keeps cameras of items the media filter excludes")
    }

    func testDerivedPageRestoresSparseSyntheticOrder() async throws {
        let root = temporaryTestRoot("FilterSparse")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceSections = [TimelineSection(offset: 0, limit: 2, list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 2)])]
        let first = try item(1, day: 1_713_571_200, camera: "A")
        let second = try item(2, day: 1_713_571_200, camera: "B")
        let snapshot = TimelineSnapshot(sections: sourceSections)
        let transport = ScannerTransport(snapshot: snapshot, pages: [0: [first, second]])
        let repository = try repository(transport: transport, root: root)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        let synthetic = TimelineSection(offset: 0, limit: 2,
            list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 2)])
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        let registration = LibraryFilterRegistration(descriptor: descriptor,
            snapshot: TimelineSnapshot(sections: [synthetic]),
            referencesBySection: [[
                .init(sourceSectionIndex: 0, sourcePageOffset: 1, itemID: second.id),
                .init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: first.id),
            ]], filter: LibraryFilter(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: snapshot).fingerprint, sourceCollection: .library(.personal))
        try await repository.registerLibraryFilter(registration)
        var result: [PhotoItem] = []
        for await event in await repository.page(synthetic, collection: descriptor) {
            if case .value(let items, let verified) = event, verified { let items = items.completeItems ?? []; result = items }
        }
        XCTAssertEqual(result.map(\.id), [2, 1])
    }
}

private actor FilterEventBox {
    private var events: [LibraryFilterControllerEvent] = []
    var verified: Int { events.last?.progress.verified ?? 0 }
    func record(_ event: LibraryFilterControllerEvent) { events.append(event) }
    func sawCamera(_ value: String) -> Bool { events.contains { $0.catalog.cameras.contains(value) } }
    func sawCameraWhileDiscovering(_ value: String) -> Bool { events.contains { $0.progress.isDiscoveringCachedPages && $0.catalog.cameras.contains(value) } }
    func latestCatalog() -> [String] { events.last?.catalog.cameras ?? [] }
    func distinctCatalogCount() -> Int { Set(events.map(\.catalog.cameras)).count }
}

private actor ScannerTransport: TestPhotosTransport {
    let snapshot: TimelineSnapshot
    let pages: [Int: [PhotoItem]]
    let persistentFailures: Set<Int>
    let delay: Duration
    private var calls: [Int: Int] = [:]
    private var requests = 0
    private var active = 0
    private var maximumActive = 0
    private let gate: TestReleaseGate<String>
    private var failsReads = false

    init(snapshot: TimelineSnapshot, pages: [Int: [PhotoItem]],
         persistentFailures: Set<Int> = [], delay: Duration = .zero, holdsReads: Bool = false) {
        self.snapshot = snapshot; self.pages = pages
        self.persistentFailures = persistentFailures; self.delay = delay
        gate = TestReleaseGate(released: holdsReads ? [] : ["reads"])
    }

    func setHoldsReads(_ holds: Bool) async {
        if holds { await gate.block("reads") } else { await gate.release("reads") }
    }
    func setFailsReads(_ fails: Bool) { failsReads = fails }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        return try fixtureDayCatalog(snapshot, initial: initial)
    }

    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        requests += 1
        let indices = snapshot.sections.indices.filter { position in
            guard let bounds = snapshot.sections[position].dateBounds else { return false }
            return bounds.start >= request.oldestDay.startTime && bounds.end <= request.newestDay.endTime
        }
        for index in indices { calls[index, default: 0] += 1 }
        active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        try await gate.wait(for: "reads")
        if delay != .zero { try await Task.sleep(for: delay) }
        if failsReads { throw TestFailure("read failure") }
        if indices.contains(where: persistentFailures.contains) { throw TestFailure("persistent failure") }
        let rows = try indices.flatMap { index in
            try pages[index, default: []].map { try fixtureItem($0, on: CaptureDay(time: snapshot.sections[index].dateBounds!.start)) }
        }
        return .init(items: Array(rows.dropFirst(request.offset).prefix(request.limit)), profile: fields)
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        let rows = Dictionary(pages.values.flatMap { $0 }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { rows[$0] }
    }

    func callCount(offset: Int) -> Int { calls[offset, default: 0] }
    func totalCalls() -> Int { calls.values.reduce(0, +) }
    func requestCount() -> Int { requests }
    func maximumConcurrentReads() -> Int { maximumActive }
    func calledOffsets() -> Set<Int> { Set(calls.keys) }
}
