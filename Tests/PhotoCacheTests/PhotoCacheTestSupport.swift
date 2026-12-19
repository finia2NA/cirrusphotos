import Foundation
import SynologyAPI
import XCTest
@_exported import TransportTestSupport
@testable import PhotoCache

struct TestFailure: LocalizedError {
    let message: String

    init(_ message: String = "Unexpected test transport call") {
        self.message = message
    }

    var errorDescription: String? { message }
}

func temporaryTestRoot(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
}

/// Polls until `predicate` holds or `timeout` elapses; the budget costs nothing when it holds early.
func waitUntil(
    timeout: Duration = .seconds(5),
    interval: Duration = .milliseconds(3),
    _ predicate: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: interval)
    }
    return await predicate()
}

/// Fixtures seed the current normalized model directly, never legacy page payloads.
func seedMetadataCatalog(_ snapshot: TimelineSnapshot, repository: CachedPhotosRepository,
                         collection: PhotoCollectionDescriptor = .library(.personal),
                         currentRun: Bool = false) async throws {
    try await repository.initializeMetadataEngine()
    let namespace = await repository.personalMetadataNamespace
    let store = await repository.store
    let days = try snapshot.sections.flatMap(\.list).map { try CollectionDayCount(day: CaptureDay(year: $0.year, month: $0.month, day: $0.day), count: $0.itemCount) }
    let catalog = try CollectionDayCatalog(days: days, completeness: .complete)
    let run = currentRun ? await repository.runID : "fixture-previous-run"
    try await store.storeMetadataCatalog(catalog, key: CollectionKey(namespace: namespace, collection: collection), validatedRun: run, admission: store.metadataAdmission(namespace))
}
func seedMetadataPage(_ items: [PhotoItem], section: TimelineSection, repository: CachedPhotosRepository,
                      collection: PhotoCollectionDescriptor = .library(.personal),
                      validatedRun: String? = nil) async throws {
    try await seedMetadataPages([(items, section)], repository: repository, collection: collection, validatedRun: validatedRun)
}
/// Seeds several day pages with one catalog write, so large fixtures do not rewrite a growing catalog per page.
func seedMetadataPages(_ pages: [(items: [PhotoItem], section: TimelineSection)], repository: CachedPhotosRepository,
                       collection: PhotoCollectionDescriptor = .library(.personal),
                       validatedRun: String? = nil) async throws {
    try await repository.initializeMetadataEngine()
    let namespace = await repository.metadataNamespace(for: collection)
    let store = await repository.store
    let key = CollectionKey(namespace: namespace, collection: collection)
    let addresses = try pages.map { try DayPageAddress(section: $0.section, collection: collection) }
    var counts = try await store.metadataCatalog(key)?.catalog.days ?? []
    for (address, page) in zip(addresses, pages) {
        counts.removeAll { $0.day == address.day }
        counts.append(try CollectionDayCount(day: address.day, count: page.section.list[0].itemCount))
    }
    let catalog = try CollectionDayCatalog(days: counts, completeness: .complete)
    let runID = await repository.runID
    let run = validatedRun?.hasPrefix(runID) == true ? runID : "fixture-previous-run"
    let admission = try await store.metadataAdmission(namespace)
    try await store.storeMetadataCatalog(catalog, key: key, validatedRun: run, admission: admission)
    for (address, page) in zip(addresses, pages) {
        let generation = try await store.metadataDayGeneration(key, day: address.day)!
        let read = try DayPageRead(address: address, dayCount: page.section.list[0].itemCount, membershipGeneration: UInt64(generation))
        try await store.storeMetadataPage(read, items: try page.items.map { try fixtureItem($0, on: address.day) }, profile: .fullPage, namespace: namespace, currentRun: run, admission: admission)
    }
}

func fixtureDayCatalog(_ snapshot: TimelineSnapshot, initial: Bool) throws -> CollectionDayCatalog {
    try CollectionDayCatalog(sections: snapshot.sections, completeness: initial ? .partial : .complete)
}
func fixtureSection(_ request: CollectionPageRequest) -> TimelineSection {
    let days = [request.newestDay, request.oldestDay].reduce(into: [CaptureDay]()) { if !$0.contains($1) { $0.append($1) } }
    return TimelineSection(offset: request.offset, limit: request.limit, list: days.map {
        TimelineDay(year: $0.year, month: $0.month, day: $0.day, itemCount: request.offset + request.limit)
    })
}
/// Most mock media payloads use a fixed timestamp; place them on their declared
/// query day so these tests exercise their own behavior rather than malformed dates.
func fixtureItem(_ item: PhotoItem, on day: CaptureDay) throws -> PhotoItem {
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as! [String: Any]
    json["time"] = day.startTime + ((item.time % 86400) + 86400) % 86400
    return try JSONDecoder().decode(PhotoItem.self, from: JSONSerialization.data(withJSONObject: json))
}
func fixtureBatch(_ items: [PhotoItem], request: CollectionPageRequest, fields: ItemFieldProfile) throws -> CollectionBatchResult {
    let corrected = try items.map { item in
        item.time >= request.oldestDay.startTime && item.time <= request.newestDay.endTime ? item : try fixtureItem(item, on: request.newestDay)
    }
    return CollectionBatchResult(items: corrected, profile: fields)
}

/// Registers a stacked view of `source` that shows `shown` for a stack whose other files are
/// `hidden`, and selects that stack. The files share one day whose page lists them in `order`.
func stackSelection(shown: Int64, hidden: [Int64], order: [Int64], source: PhotoCollectionDescriptor,
                    timeline: TimelineSnapshot, repository: CachedPhotosRepository) async throws -> PhotoSelectionSnapshot {
    func reference(_ id: Int64) throws -> LibraryFilterReference {
        LibraryFilterReference(sourceSectionIndex: 0, sourcePageOffset: try XCTUnwrap(order.firstIndex(of: id)), itemID: id)
    }
    let day = try XCTUnwrap(timeline.sections.first?.list.first)
    let snapshot = TimelineSnapshot(sections: [TimelineSection(offset: 0, limit: 1, list: [
        TimelineDay(year: day.year, month: day.month, day: day.day, itemCount: 1)])])
    let registration = LibraryFilterRegistration(descriptor: .libraryFilter(UUID(), scope: source.contentScope), snapshot: snapshot,
        referencesBySection: [[try reference(shown)]], filter: LibraryFilter(), revision: 1,
        sourceFingerprint: LibraryIndex(snapshot: timeline).fingerprint, sourceCollection: source,
        stackMembers: [shown: try hidden.map(reference)])
    let authority = try await repository.registerLibraryFilter(registration)
    return PhotoSelectionSnapshot(collection: registration.descriptor, timeline: snapshot,
        timelineFingerprint: LibraryIndex(snapshot: snapshot).fingerprint, selectedOrdinals: IndexSet(integer: 0),
        knownItemIDsByOrdinal: [0: shown], authority: authority)
}
