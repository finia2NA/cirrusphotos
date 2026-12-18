import AppKit
import Foundation
@testable import PhotoCache
import SynologyAPI
import XCTest
@testable import CirrusPhotosApp

/// A Personal Library whose photos can change, recording original downloads.
private actor GridEditTransport: TestPhotosTransport {
    static let day: Int64 = 1_712_102_400
    private var files: [(id: Int64, name: String, time: Int64)] = [
        (1, "A.JPG", day + 30), (2, "A.ARW", day + 20), (3, "B.JPG", day + 10)
    ]
    private(set) var downloadedIDs: [Int64] = []

    func addNewerPhoto() { files.insert((4, "C.JPG", Self.day + 86_400), at: 0) }

    private func photo(_ file: (id: Int64, name: String, time: Int64)) throws -> PhotoItem {
        try JSONDecoder().decode(PhotoItem.self, from: Data("""
        {"id":\(file.id),"filename":"\(file.name)","folder_id":10,"filesize":1,"time":\(file.time),"type":"photo",
         "additional":{"resolution":{"width":100,"height":100}}}
        """.utf8))
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        var counts: [CaptureDay: Int] = [:]
        if collection == .library(.personal) {
            for file in files { counts[try CaptureDay(time: file.time), default: 0] += 1 }
        }
        let days = counts.keys.sorted(by: >).map { TimelineDay(year: $0.year, month: $0.month, day: $0.day, itemCount: counts[$0]!) }
        return try CollectionDayCatalog(sections: days.isEmpty ? [] : [TimelineSection(offset: 0, limit: files.count, list: days)],
                                        completeness: .complete)
    }

    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult {
        let inRange = files.filter { $0.time >= request.oldestDay.startTime && $0.time <= request.newestDay.endTime }
        return CollectionBatchResult(items: try inRange.dropFirst(request.offset).prefix(request.limit).map(photo), profile: fields)
    }

    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem] { try files.filter { ids.contains($0.id) }.map(photo) }
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor { throw SynologyAPIError.api(103) }

    func downloadPhotos(itemIDs: [Int64], kind: PhotoDownloadKind, space: PhotoSpace,
                        progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoDownloadResponse {
        downloadedIDs += itemIDs
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = files.first { $0.id == itemIDs[0] }!.name
        let file = directory.appendingPathComponent(name)
        try Data("image".utf8).write(to: file)
        return PhotoDownloadResponse(temporaryURL: file, filename: name)
    }
}

private extension CachedPhotosRepository {
    func holdReset(_ held: Bool) { metadata.resetInProgress = held }
}

/// Edit With from the grid's context menu, from the coordinator to the opened copy.
@MainActor
final class GridEditWithTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let root = temporaryTestRoot("GridEditWith")
        let transport = GridEditTransport()
        let repository: CachedPhotosRepository
        let activity = ActivityCenter()
        let model: LibraryModel
        let coordinator = LibraryBrowserScrollView.Coordinator()
        var opened: [String] { openedFiles.names }
        private let openedFiles = OpenedFiles()

        init() throws {
            let edits = root.appendingPathComponent("Edits"), openedFiles = openedFiles
            repository = try CachedPhotosRepository(credentials: .init(username: "test", password: "test"),
                                                    cacheRoot: root.appendingPathComponent("cache"), transport: transport)
            let downloads = PhotoDownloadManager(activity: activity, editDirectoryProvider: { edits },
                                                 editorOpener: { file, _ in openedFiles.names.append(file.lastPathComponent) })
            model = LibraryModel(session: AppSession(preferences: AppPreferences(), repository: repository, activity: activity,
                                                     downloads: downloads))
            let model = model
            coordinator.onEdit = { model.editSelection($0, photo: $1, application: $2, files: $3) }
        }

        /// Shows the Library timeline with its pages read.
        func showLibrary() async throws {
            let snapshot = try await repository.verifiedTimelineSnapshot(collection: .library(.personal))
            try await show(snapshot, collection: .library(.personal),
                           authority: await repository.selectionAuthority(collection: .library(.personal), snapshot: snapshot))
        }

        /// Shows the Library with RAW files stacked behind their JPEG.
        func showStacks() async throws {
            try await showLibrary()
            let snapshot = try XCTUnwrap(coordinator.timelineSnapshot)
            let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: .library(.personal))
            await controller.indexCachedPages()
            var filter = LibraryFilter()
            filter.stacking = StackingRule(candidates: .rawWithOthers, match: .nameAndFolder, display: .processed)
            let registration = await controller.apply(filter)
            await controller.shutdown()
            let authority = try await repository.registerLibraryFilter(registration)
            let members = registration.stackMembers.mapValues { $0.map(\.itemID) }
            XCTAssertEqual(members, [1: [2]])
            model.registerSessionCollection(registration.descriptor, snapshot: registration.snapshot, authority: authority,
                                            source: .library(.personal), stackMembers: members, stackSummaries: registration.stackSummaries)
            coordinator.stackMembers = members
            coordinator.stackSummaries = registration.stackSummaries
            try await show(registration.snapshot, collection: registration.descriptor, authority: authority)
        }

        private func show(_ snapshot: TimelineSnapshot, collection: PhotoCollectionDescriptor,
                          authority: PhotoSelectionAuthority?) async throws {
            let index = LibraryIndex(snapshot: snapshot)
            coordinator.collection = collection
            coordinator.timelineSnapshot = snapshot
            coordinator.selectionAuthority = try XCTUnwrap(authority)
            coordinator.index = index
            coordinator.selectionState.bind(to: index.fingerprint)
            coordinator.pages = [:]
            for (position, section) in index.sections.enumerated() {
                for await event in await repository.page(section, collection: collection) {
                    if case .value(let page, _) = event {
                        coordinator.pages[position] = LibraryPage(sectionIndex: position, slots: page.slots, verified: page.verified)
                    }
                }
            }
            XCTAssertTrue(coordinator.pages.values.allSatisfy(\.verified))
            coordinator.geometry = LibraryViewportGeometry(index: index, width: 600, itemsPerRow: 3)
            coordinator.geometry?.reconcile(pages: coordinator.pages)
        }

        /// The NAS gains a photo and the repository reads it, before the grid shows the new timeline.
        func advanceRepository() async throws {
            let shown = await repository.latestTimelineSnapshot(collection: .library(.personal))
            await transport.addNewerPhoto()
            try await repository.refreshMetadata()
            let latest = try await repository.verifiedTimelineSnapshot(collection: .library(.personal))
            XCTAssertNotEqual(latest.fingerprint, shown?.fingerprint)
        }

        /// Chooses the first application of Edit With on the photo and waits for the result.
        func edit(_ id: Int64) async throws -> ActivityEntry {
            let frame = try XCTUnwrap(coordinator.geometry?.frame(forItem: id))
            let menu = try XCTUnwrap(coordinator.contextMenu(at: CGPoint(x: frame.midX, y: frame.midY)))
            var applications = try XCTUnwrap(menu.items.first { $0.title == "Edit With" }?.submenu)
            if let all = applications.items.first?.submenu { applications = all }
            try XCTSkipIf(applications.items.count < 2, "No application opens JPEG files on this Mac")
            applications.performActionForItem(at: 0)
            let activity = activity
            let settled = await waitUntil { activity.entries.first?.phase.isSettled == true }
            XCTAssertTrue(settled)
            return try XCTUnwrap(activity.entries.first)
        }
    }

    @MainActor
    private final class OpenedFiles { var names: [String] = [] }

    private func fixture() throws -> Fixture {
        _ = NSApplication.shared
        let fixture = try Fixture()
        let root = fixture.root
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return fixture
    }

    func testEditOpensTheClickedPhotoWhenTheRepositoryTimelineMovedOn() async throws {
        let fixture = try fixture()
        try await fixture.showLibrary()
        try await fixture.advanceRepository()
        let entry = try await fixture.edit(3)
        XCTAssertEqual(entry.phase, .succeeded, entry.detail ?? "")
        XCTAssertEqual(fixture.opened, ["B.JPG"])
        let downloaded = await fixture.transport.downloadedIDs
        XCTAssertEqual(downloaded, [3])
    }

    func testEditOpensTheClickedPhotoDuringAMetadataReset() async throws {
        let fixture = try fixture()
        try await fixture.showLibrary()
        await fixture.repository.holdReset(true)
        let entry = try await fixture.edit(3)
        XCTAssertEqual(entry.phase, .succeeded, entry.detail ?? "")
        XCTAssertEqual(fixture.opened, ["B.JPG"])
    }

    func testEditOpensAPhotoOutsideAStackWhenTheStackedViewIsOutdated() async throws {
        let fixture = try fixture()
        try await fixture.showStacks()
        try await fixture.advanceRepository()
        let entry = try await fixture.edit(3)
        XCTAssertEqual(entry.phase, .succeeded, entry.detail ?? "")
        XCTAssertEqual(fixture.opened, ["B.JPG"])
    }

    func testEditOpensEveryVerifiedFileOfAStack() async throws {
        let fixture = try fixture()
        try await fixture.showStacks()
        let entry = try await fixture.edit(1)
        XCTAssertEqual(entry.phase, .succeeded, entry.detail ?? "")
        XCTAssertEqual(fixture.opened, ["A.JPG", "A.ARW"])
    }

    /// Opening only the shown file would silently leave out the stack's others.
    func testEditFailsWhenAStacksFilesCannotBeVerified() async throws {
        let fixture = try fixture()
        try await fixture.showStacks()
        try await fixture.advanceRepository()
        let entry = try await fixture.edit(1)
        XCTAssertEqual(entry.phase, .failed)
        XCTAssertEqual(fixture.opened, [])
    }

    /// A photo shown from unvalidated metadata may have changed on the NAS.
    func testEditStillVerifiesAPhotoShownFromUnverifiedMetadata() async throws {
        let fixture = try fixture()
        try await fixture.showLibrary()
        fixture.coordinator.pages = fixture.coordinator.pages.mapValues { page in
            LibraryPage(sectionIndex: page.sectionIndex,
                        slots: page.slots.map { PhotoItemSlot(itemID: $0.itemID, item: $0.item, verified: false) }, verified: false)
        }
        await fixture.repository.holdReset(true)
        let refused = try await fixture.edit(3)
        XCTAssertEqual(refused.phase, .failed)
        await fixture.repository.holdReset(false)
        let verified = try await fixture.edit(3)
        XCTAssertEqual(verified.phase, .succeeded, verified.detail ?? "")
        XCTAssertEqual(fixture.opened, ["B.JPG"])
    }

    /// Selection actions work again once the timeline has reloaded after a reset.
    func testAResetLeavesTheShownTimelineWithACurrentAuthority() async throws {
        let fixture = try fixture()
        let model = fixture.model, repository = fixture.repository, library = PhotoCollectionDescriptor.library(.personal)
        await model.load()
        let old = try XCTUnwrap(model.snapshot(for: library))
        await fixture.transport.addNewerPhoto()
        try await repository.revalidateAllMetadata()
        let reloaded = await waitUntil {
            model.timelineVerified(for: library) && model.snapshot(for: library).map { $0.fingerprint != old.fingerprint } == true
        }
        XCTAssertTrue(reloaded)
        let shown = try XCTUnwrap(model.snapshot(for: library))
        let resolved = await SelectionItemResolver(repository: repository).resolve(PhotoSelectionSnapshot(
            collection: library, timeline: shown, timelineFingerprint: shown.fingerprint, selectedOrdinals: [0],
            knownItemIDsByOrdinal: [:], authority: model.selectionAuthority(for: library)))
        XCTAssertEqual(resolved?.map(\.id), [4])
    }
}
