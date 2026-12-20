import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

private actor FailedSignInTransport: TestPhotosTransport {
    func login(credentials: SynologyCredentials) async throws { throw SynologyAPIError.transport("fixture offline") }
}

final class LibraryFilterCacheDeliveryTests: XCTestCase {
    private let section = TimelineSection(offset: 0, limit: 1,
        list: [TimelineDay(year: 2024, month: 4, day: 20, itemCount: 1)])

    private func photo() throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":1,"filename":"one.JPG","time":1713571200,"type":"photo",
         "additional":{"exif":{"camera":"Audit Camera"}}}
        """.utf8))
    }

    private func seed(_ repository: CachedPhotosRepository) async throws {
        try await seedMetadataPage([photo()], section: section, repository: repository)
    }

    func testOrdinaryPageEmitsCacheBeforeBlockedValidation() async throws {
        let root = temporaryTestRoot("AuditOrdinaryPage")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AuditBlockedTransport(snapshot: .init(sections: [section]), items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        try await seed(repository)
        let values = AuditValues()
        let reading = Task { [section] in
            for await event in await repository.page(section, collection: .library(.personal)) {
                if case .value(let items, _) = event { let items = items.completeItems ?? []; await values.add(items) }
            }
        }
        let started = await waitUntil { await transport.started }
        XCTAssertTrue(started)
        let cachedArrived = await waitUntil { await values.count > 0 }
        XCTAssertTrue(cachedArrived)
        await transport.release()
        await reading.value
    }

    func testLibraryFilterEmitsCacheBeforeBlockedValidation() async throws {
        let root = temporaryTestRoot("AuditFilteredPage")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AuditBlockedTransport(snapshot: .init(sections: [section]), items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        try await seed(repository)
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        try await repository.registerLibraryFilter(.init(descriptor: descriptor,
            snapshot: .init(sections: [section]), referencesBySection: [[
                .init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1)
            ]], filter: LibraryFilter(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: .init(sections: [section])).fingerprint, sourceCollection: .library(.personal)))
        let values = AuditValues()
        let reading = Task { [section] in
            for await event in await repository.page(section, collection: descriptor) {
                if case .value(let items, _) = event { let items = items.completeItems ?? []; await values.add(items) }
            }
        }
        let started = await waitUntil { await transport.started }
        XCTAssertTrue(started)
        let cachedArrived = await waitUntil { await values.count > 0 }
        XCTAssertTrue(cachedArrived, "Cached filtered items must arrive while source validation is blocked")
        await transport.release()
        await reading.value
        let finalCount = await values.count
        XCTAssertGreaterThan(finalCount, 0)
    }

    func testUnverifiedSourceMembershipKeepsDerivedSlotsUnverified() async throws {
        let root = temporaryTestRoot("FilterSourceAuthority")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AuditBlockedTransport(snapshot: .init(sections: [section]), items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        let run = await repository.runID
        try await seedMetadataPage([photo()], section: section, repository: repository, collection: .favorites(.personal), validatedRun: run)
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        try await repository.registerLibraryFilter(.init(descriptor: descriptor, snapshot: .init(sections: [section]),
            referencesBySection: [[.init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1, sourceVerified: false)]],
            filter: .init(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: .init(sections: [section])).fingerprint,
            sourceCollection: .favorites(.personal)))
        var pages: [PhotoPageSnapshot] = []
        for await event in await repository.page(section, collection: descriptor, allowNetwork: false) {
            if case .value(let page, _) = event { pages.append(page) }
        }
        let page = try XCTUnwrap(pages.first)
        XCTAssertEqual(page.slots.first?.item?.id, 1)
        XCTAssertFalse(page.membershipVerified)
        XCTAssertEqual(page.slots.first?.verified, false)
    }

    func testUnverifiedSourceReportsFailedSignIn() async throws {
        let root = temporaryTestRoot("FilterSignIn")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root,
                                                    transport: FailedSignInTransport())
        try await seed(repository)
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        try await repository.registerLibraryFilter(.init(descriptor: descriptor, snapshot: .init(sections: [section]),
            referencesBySection: [[.init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1, sourceVerified: false)]],
            filter: .init(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: .init(sections: [section])).fingerprint,
            sourceCollection: .library(.personal)))
        var failed = false
        for await event in await repository.page(section, collection: descriptor) {
            if case .failure = event { failed = true }
        }
        XCTAssertTrue(failed)
    }

    func testExplicitReconciliationDiscoversDirectlySeededPages() async throws {
        let root = temporaryTestRoot("AuditLateCache")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: [section])
        let transport = AuditBlockedTransport(snapshot: snapshot, items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        await controller.indexCachedPages()
        // Direct store seeding bypasses repository page notifications.
        try await seed(repository)
        _ = await controller.apply(LibraryFilter(cameras: ["Audit Camera"]))
        await controller.indexCachedPages(reconcile: true)
        let registration = await controller.currentEvent().registration
        XCTAssertEqual(registration?.referencesBySection.flatMap { $0 }.map(\.itemID), [1])
        let freshController = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        _ = await freshController.apply(LibraryFilter(cameras: ["Audit Camera"]))
        await freshController.indexCachedPages()
        let fresh = await freshController.currentEvent().registration
        XCTAssertEqual(fresh?.referencesBySection.flatMap { $0 }.map(\.itemID), [1])
        await controller.shutdown()
        await freshController.shutdown()
    }

    func testRepositoryPageArrivalUpdatesActiveFilterWithoutUIForwarding() async throws {
        let root = temporaryTestRoot("FilterRepositoryArrival")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = TimelineSnapshot(sections: [section])
        let transport = AuditBlockedTransport(snapshot: snapshot, items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
        _ = await controller.apply(LibraryFilter(cameras: ["Audit Camera"]))
        let values = AuditFilterEvents()
        let observation = Task {
            for await event in await controller.observe() { await values.record(event) }
        }
        await transport.release()
        for await _ in await repository.page(section, collection: .library(.personal)) {}
        let updated = await waitUntil { await values.ids == [1] }
        XCTAssertTrue(updated)
        await controller.shutdown()
        await observation.value
        let observers = await repository.collectionPageObserverCountForTests()
        XCTAssertEqual(observers, 0)
    }

    func testKnownSecondSlotArrivesBeforeMissingFirstDetailLookup() async throws {
        let root = temporaryTestRoot("FilterSparseCanonical"); defer { try? FileManager.default.removeItem(at: root) }
        let daySection = TimelineSection(offset: 0, limit: 2, list: [.init(year: 2024, month: 4, day: 20, itemCount: 2)])
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo())) as! [String: Any]
        json["id"] = 99
        let missing = try JSONDecoder().decode(PhotoItem.self, from: JSONSerialization.data(withJSONObject: json))
        let snapshot = TimelineSnapshot(sections: [daySection])
        let transport = AuditBlockedTransport(snapshot: snapshot, items: [missing, try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        try await seedMetadataPage([missing, photo()], section: daySection, repository: repository)
        try await repository.store.evictMetadataDetails(namespace: repository.personalMetadataNamespace, itemIDs: [99])
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        try await repository.registerLibraryFilter(.init(descriptor: descriptor, snapshot: snapshot, referencesBySection: [[
            .init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 99), .init(sourceSectionIndex: 0, sourcePageOffset: 1, itemID: 1)
        ]], filter: .init(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: snapshot).fingerprint, sourceCollection: .library(.personal)))
        var iterator = await repository.page(daySection, collection: descriptor).makeAsyncIterator()
        guard case .value(let cached, false) = await iterator.next() else { return XCTFail("Missing sparse cached page") }
        XCTAssertEqual(cached.slots.map(\.itemID), [99, 1])
        XCTAssertNil(cached.slots[0].item); XCTAssertEqual(cached.slots[1].item?.id, 1)
        await transport.release()
        guard case .value(let current, true) = await iterator.next() else { return XCTFail("Missing current replacement") }
        XCTAssertEqual(current.slots.map(\.itemID), [99, 1])
    }

    func testFailedValidationKeepsCachedFilteredItems() async throws {
        let root = temporaryTestRoot("FilterValidationFailure")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AuditBlockedTransport(snapshot: .init(sections: [section]), items: [], failAfterRelease: true)
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        try await seed(repository)
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        try await repository.registerLibraryFilter(.init(descriptor: descriptor,
            snapshot: .init(sections: [section]), referencesBySection: [[
                .init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1)
            ]], filter: LibraryFilter(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: .init(sections: [section])).fingerprint, sourceCollection: .library(.personal)))
        await transport.release()
        var latest: [Int64] = []
        var sawFailure = false
        for await event in await repository.page(section, collection: descriptor) {
            switch event {
            case .value(let items, let verified): let items = items.completeItems ?? [];
                XCTAssertFalse(verified)
                latest = items.map(\.id)
            case .failure: sawFailure = true
            }
        }
        XCTAssertEqual(latest, [1])
        XCTAssertTrue(sawFailure)
    }

    func testUnregisteredFilterRejectsLateValidation() async throws {
        try await assertLateValidation(.unregister, delivered: 1)
    }

    /// A filter follows the timeline it was scanned on; the app re-registers it when that changes.
    func testChangedSourceTimelineStillDeliversLateValidation() async throws {
        try await assertLateValidation(.changeTimeline, delivered: 2)
    }

    /// A filter re-registers whenever its scan grows; a page whose own membership is unchanged
    /// still finishes, so one-shot readers such as the info panel get its items.
    func testReplacementWithSameSectionMembershipStillDeliversLateValidation() async throws {
        try await assertLateValidation(.replace(sameMembership: true), delivered: 2)
    }

    func testReplacementThatChangesSectionMembershipRejectsLateValidation() async throws {
        try await assertLateValidation(.replace(sameMembership: false), delivered: 1)
    }

    func testRegistrationAcceptsAScanOfAnOlderSourceTimeline() async throws {
        let root = temporaryTestRoot("FilterOlderSource")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AuditBlockedTransport(snapshot: .init(sections: [section]), items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        let rendered = TimelineSnapshot(sections: [])
        _ = try await repository.registerLibraryFilter(.init(descriptor: .libraryFilter(UUID(), scope: .space(.personal)),
            snapshot: rendered, referencesBySection: [], filter: LibraryFilter(), revision: 1,
            sourceFingerprint: LibraryIndex(snapshot: rendered).fingerprint, sourceCollection: .library(.personal)))
    }

    private enum LateChange { case unregister, changeTimeline, replace(sameMembership: Bool) }

    private func assertLateValidation(_ change: LateChange, delivered: Int) async throws {
        let root = temporaryTestRoot("FilterLateValidation")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = AuditBlockedTransport(snapshot: .init(sections: [section]), items: [try photo()])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        for await _ in await repository.timeline(collection: .library(.personal)) {}
        try await seed(repository)
        let descriptor = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        let member = LibraryFilterReference(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1)
        let registration = { [section] (revision: UInt64, references: [LibraryFilterReference]) in
            LibraryFilterRegistration(descriptor: descriptor, snapshot: .init(sections: [section]),
                referencesBySection: [references], filter: LibraryFilter(), revision: revision,
                sourceFingerprint: LibraryIndex(snapshot: .init(sections: [section])).fingerprint,
                sourceCollection: .library(.personal))
        }
        try await repository.registerLibraryFilter(registration(1, [member]))
        let values = AuditValues()
        let reading = Task { [section] in
            for await event in await repository.page(section, collection: descriptor) {
                if case .value(let items, _) = event { let items = items.completeItems ?? []; await values.add(items) }
            }
        }
        let started = await waitUntil { await transport.started }
        XCTAssertTrue(started)
        let cached = await waitUntil { await values.count == 1 }
        XCTAssertTrue(cached)
        switch change {
        case .changeTimeline: await repository.replacePersonalTimelineForTests(.init(sections: []))
        case .unregister: await repository.unregisterLibraryFilter(descriptor)
        case .replace(let same):
            try await repository.registerLibraryFilter(registration(2, same ? [member] : []))
        }
        await transport.release()
        await reading.value
        let count = await values.count
        XCTAssertEqual(count, delivered)
    }

    func testPageHintsCoalesceWithoutLosingDescriptorsAndResetDetachesObserver() async throws {
        let root = temporaryTestRoot("FilterPageHints")
        defer { try? FileManager.default.removeItem(at: root) }
        let sections = (1...20).map { day in
            TimelineSection(offset: 0, limit: 1,
                list: [TimelineDay(year: 2024, month: 4, day: day, itemCount: 1)])
        }
        let transport = AuditBlockedTransport(snapshot: .init(sections: sections), items: [])
        let repository = try CachedPhotosRepository(credentials: .init(username: "audit", password: "pw"), cacheRoot: root, transport: transport)
        let observation = await repository.observeCollectionPages(collection: .library(.personal), sections: Set(sections))
        await repository.publishCollectionPagesForTests(sections)
        let pending = await repository.takeCollectionPageChanges(observation.id)
        XCTAssertEqual(pending, Set(sections))
        let drained = await repository.takeCollectionPageChanges(observation.id)
        XCTAssertTrue(drained.isEmpty)
        try await repository.clearMetadataCache()
        let observers = await repository.collectionPageObserverCountForTests()
        XCTAssertEqual(observers, 0)
    }
}

private actor AuditFilterEvents {
    var ids: [Int64] = []
    func record(_ event: LibraryFilterControllerEvent) {
        ids = event.registration?.referencesBySection.flatMap { $0 }.map(\.itemID) ?? []
    }
}

private extension CachedPhotosRepository {
    func collectionPageObserverCountForTests() -> Int { metadata.collectionPageObservers.count }
    func replacePersonalTimelineForTests(_ snapshot: TimelineSnapshot) {
        metadata.latestTimelines[.library(.personal)] = snapshot
    }
    func publishCollectionPagesForTests(_ sections: [TimelineSection]) {
        for section in sections {
            if let key = CacheKey.page(scope: .space(.personal), namespace: namespace, section: section, collection: .library(.personal)) { publishCollectionPage(key: key) }
        }
    }
}

private actor AuditValues {
    var count = 0
    var latestIDs: [Int64] = []
    func add(_ items: [PhotoItem]) {
        if !items.isEmpty { count += 1; latestIDs = items.map(\.id) }
    }
}

private actor AuditBlockedTransport: TestPhotosTransport {
    let snapshot: TimelineSnapshot
    let values: [PhotoItem]
    var started = false
    private var blocked: CheckedContinuation<Void, Never>?
    private var released = false
    let failAfterRelease: Bool
    init(snapshot: TimelineSnapshot, items: [PhotoItem], failAfterRelease: Bool = false) {
        self.snapshot = snapshot; values = items; self.failAfterRelease = failAfterRelease
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        return try fixtureDayCatalog(snapshot, initial: initial)
    }
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {

        started = true
        if !released { await withCheckedContinuation { blocked = $0 } }
        if failAfterRelease { throw TestFailure("Validation unavailable") }
        return try fixtureBatch(values, request: request, fields: fields)
    }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] {
        started = true
        if !released { await withCheckedContinuation { blocked = $0 } }
        if failAfterRelease { throw TestFailure("Validation unavailable") }
        return values.filter { ids.contains($0.id) }
    }
    func release() { released = true; blocked?.resume(); blocked = nil }
}
