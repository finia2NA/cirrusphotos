import Foundation
@testable import PhotoCache
import SynologyAPI
import XCTest
@testable import CirrusPhotosApp

/// Interrupts the named files with a cancellation error while the upload task keeps running.
private actor InterruptedUploadTransport: TestPhotosTransport {
    let interrupted: Set<String>
    let held = TestReleaseGate<Bool>()
    let holds: Bool
    private(set) var sent: [String] = []
    private(set) var attempts = 0
    init(interrupted: Set<String> = [], holds: Bool = false) { self.interrupted = interrupted; self.holds = holds }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [], completeness: .complete)
    }
    func uploadPhoto(at url: URL, destination: PhotoUploadDestination,
                     progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoUploadResult {
        attempts += 1
        if holds { try await held.wait(for: true) }
        if interrupted.contains(url.lastPathComponent) { throw CancellationError() }
        sent.append(url.lastPathComponent)
        return try JSONDecoder().decode(PhotoUploadResult.self, from: Data(#"{"action":"new","id":1,"unit_id":2}"#.utf8))
    }
}

/// Times out on the first download and answers later ones.
private actor FilteredDownloadTransport: TestPhotosTransport {
    let rows: [PhotoItem]
    private(set) var calls = 0
    private(set) var spaces: [PhotoSpace] = []
    private(set) var downloadedIDs: [[Int64]] = []
    init(rows: [PhotoItem] = []) { self.rows = rows }
    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { rows.filter { ids.contains($0.id) } }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [CollectionDayCount(day: CaptureDay(year: 2024, month: 1, day: 1), count: 1)], completeness: .complete)
    }
    func downloadPhotos(itemIDs: [Int64], kind: PhotoDownloadKind, space: PhotoSpace,
                        progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoDownloadResponse {
        calls += 1
        spaces.append(space)
        downloadedIDs.append(itemIDs)
        if calls == 1 { throw SynologyAPIError.transport("The request timed out.") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("a.jpg")
        try Data("image".utf8).write(to: file)
        return PhotoDownloadResponse(temporaryURL: file, filename: "a.jpg")
    }
}

@MainActor
final class TransferOutcomeTests: XCTestCase {
    private func repository(_ transport: any PhotosTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "test", password: "test"),
                                   cacheRoot: root.appendingPathComponent("cache"), transport: transport)
    }

    private func upload(interrupting names: Set<String>, _ check: (ActivityEntry, InterruptedUploadTransport) async -> Void) async throws {
        let root = temporaryTestRoot("InterruptedUpload"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = InterruptedUploadTransport(interrupted: names)
        let activity = ActivityCenter()
        let uploads = PhotoUploadManager(activity: activity)
        XCTAssertTrue(uploads.start(["a.jpg", "b.jpg"].map { URL(fileURLWithPath: "/fixture/\($0)") },
                                    repository: try repository(transport, root: root), destination: .timeline(.personal)) {})
        let settled = await waitUntil { activity.entries.first?.phase.isSettled == true }
        XCTAssertTrue(settled)
        await check(try XCTUnwrap(activity.entries.first), transport)
        uploads.end()
    }

    func testInterruptedUploadsAreNeverReportedAsUploaded() async throws {
        try await upload(interrupting: ["a.jpg", "b.jpg"]) { entry, transport in
            let sent = await transport.sent
            XCTAssertEqual(sent, [])
            XCTAssertTrue(entry.phase.needsAttention, "\(entry.phase)")
            XCTAssertEqual(entry.failedItems.count, 2)
        }
    }

    func testUploadInterruptedAfterASuccessFailsOnlyTheInterruptedFile() async throws {
        try await upload(interrupting: ["b.jpg"]) { entry, transport in
            let sent = await transport.sent
            XCTAssertEqual(sent, ["a.jpg"])
            XCTAssertTrue(entry.phase.needsAttention, "\(entry.phase)")
            XCTAssertEqual(entry.failedItems.compactMap(\.fileURL?.lastPathComponent), ["b.jpg"])
        }
    }

    func testCancellingAnUploadIsReportedAsCancelled() async throws {
        let root = temporaryTestRoot("CancelledUpload"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = InterruptedUploadTransport(holds: true)
        let activity = ActivityCenter()
        let uploads = PhotoUploadManager(activity: activity)
        XCTAssertTrue(uploads.start([URL(fileURLWithPath: "/fixture/a.jpg"), URL(fileURLWithPath: "/fixture/b.jpg")],
                                    repository: try repository(transport, root: root), destination: .timeline(.personal)) {})
        let started = await waitUntil { await transport.attempts == 1 }
        XCTAssertTrue(started)
        uploads.cancel()
        let settled = await waitUntil { activity.entries.first?.phase.isSettled == true }
        XCTAssertTrue(settled)
        XCTAssertEqual(activity.entries.first?.phase, .cancelled)
        let attempts = await transport.attempts
        XCTAssertEqual(attempts, 1, "The remaining files are not sent")
    }

    func testFilteredDownloadRetriesAfterTheFilterCloses() async throws {
        let root = temporaryTestRoot("FilteredRetry"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = FilteredDownloadTransport()
        let repository = try repository(transport, root: root)
        let section = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 1)])
        let snapshot = TimelineSnapshot(sections: [section])
        let filter = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.shared))
        try await repository.registerLibraryFilter(.init(descriptor: filter, snapshot: snapshot,
            referencesBySection: [[.init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1)]],
            filter: LibraryFilter(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: snapshot).fingerprint,
            sourceCollection: .library(.shared)))
        let photo = try JSONDecoder().decode(PhotoItem.self, from: Data(#"{"id":1,"filename":"a.jpg","time":1704067200,"type":"photo"}"#.utf8))
        let activity = ActivityCenter()
        let downloads = PhotoDownloadManager(activity: activity)
        downloads.start(repository: repository, source: .items([photo], collection: filter), kind: .original, directory: root)
        let failed = await waitUntil { activity.entries.first?.phase == .failed }
        XCTAssertTrue(failed)

        await repository.unregisterLibraryFilter(filter)
        activity.retryAllFailed()
        let settled = await waitUntil { activity.entries.first?.phase.isSettled == true }
        XCTAssertTrue(settled)
        XCTAssertEqual(activity.entries.first?.phase, .succeeded, activity.entries.first?.failure?.message ?? "")
        let spaces = await transport.spaces
        XCTAssertEqual(spaces, [.shared, .shared], "The retry keeps the filter's own space")
    }

    func testEditRetryOpensTheWholeStackAfterTheStackedViewCloses() async throws {
        let root = temporaryTestRoot("EditRetry"); defer { try? FileManager.default.removeItem(at: root) }
        let photos = try JSONDecoder().decode([PhotoItem].self, from: Data("""
        [{"id":1,"filename":"A.JPG","folder_id":10,"time":1704067200,"type":"photo","additional":{"gps":{"latitude":10,"longitude":20}}},
         {"id":2,"filename":"A.ARW","folder_id":10,"time":1704067200,"type":"photo","additional":{"gps":{"latitude":10,"longitude":20}}}]
        """.utf8))
        let transport = FilteredDownloadTransport(rows: photos)
        let repository = try repository(transport, root: root)
        try await repository.initializeMetadataEngine()
        let namespace = await repository.personalMetadataNamespace
        _ = try await repository.store.storeMetadataDetails(photos, namespace: namespace, currentRun: repository.runID,
                                                            admission: repository.store.metadataAdmission(namespace))
        let records = try await repository.store.metadataCachedLocations(namespace)
        let locations = await repository.acceptLocationRecords(records, space: .personal)
        let map = try await repository.registerMapFilter(itemIDs: [1, 2], locationRevision: locations.revision)
        let controller = LibraryFilterController(repository: repository, snapshot: map.snapshot, sourceCollection: map.descriptor)
        await controller.indexCachedPages()
        var filter = LibraryFilter()
        filter.stacking = StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .processed)
        let stacked = await controller.apply(filter)
        XCTAssertEqual(stacked.stackMembers.mapValues { $0.map(\.itemID) }, [1: [2]])
        try await repository.registerLibraryFilter(stacked)

        let activity = ActivityCenter()
        var opened = 0
        let downloads = PhotoDownloadManager(activity: activity, editDirectoryProvider: { root.appendingPathComponent("Edits") },
                                             editorOpener: { _, _ in opened += 1 })
        downloads.edit(repository: repository, snapshot: nil, selection: nil, item: photos[0], collection: stacked.descriptor,
                       applicationURL: URL(fileURLWithPath: "/Applications/Editor.app"))
        let failed = await waitUntil { activity.entries.first?.phase == .failed }
        XCTAssertTrue(failed)
        let attempted = await transport.downloadedIDs
        XCTAssertEqual(attempted, [[1]], activity.entries.first?.failure?.message ?? "")

        await controller.shutdown()
        await repository.unregisterLibraryFilter(stacked.descriptor)
        activity.retryAllFailed()
        let settled = await waitUntil { activity.entries.first?.phase.isSettled == true }
        XCTAssertTrue(settled)
        XCTAssertEqual(activity.entries.first?.phase, .succeeded, activity.entries.first?.failure?.message ?? "")
        let downloaded = await transport.downloadedIDs
        XCTAssertEqual(downloaded, [[1], [1], [2]])
        XCTAssertEqual(opened, 2)
    }
}
