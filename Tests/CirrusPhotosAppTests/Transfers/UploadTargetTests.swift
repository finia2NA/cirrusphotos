import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

private actor IdleTransport: TestPhotosTransport {}

/// `/` holds `/Tri` and `/Trips`; `/Trips` holds `/Trips/2024`.
private actor FolderTransport: TestPhotosTransport {
    private static let folders = [(id: 1, parent: 0, name: "/"), (id: 2, parent: 1, name: "/Tri"),
                                  (id: 3, parent: 1, name: "/Trips"), (id: 4, parent: 3, name: "/Trips/2024")]
    func login(credentials: SynologyCredentials) async throws {}
    func folder(id: Int64, space: PhotoSpace) async throws -> FolderSummary {
        try Self.decode(Self.folders.first { $0.id == max(Int(id), 1) }!)
    }
    func folders(parentID: Int64, space: PhotoSpace) async throws -> [FolderSummary] {
        try Self.folders.filter { $0.parent == Int(parentID) }.map(Self.decode)
    }
    private static func decode(_ folder: (id: Int, parent: Int, name: String)) throws -> FolderSummary {
        try JSONDecoder().decode(FolderSummary.self, from: Data(#"{"id":\#(folder.id),"parent":\#(folder.parent),"name":"\#(folder.name)"}"#.utf8))
    }
}

@MainActor
final class UploadTargetTests: XCTestCase {
    /// File ▸ Upload offers the collections a Finder drop uploads to, and nothing else.
    func testUploadTargetFollowsTheShownCollection() throws {
        let root = temporaryTestRoot("UploadTarget")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    cacheRoot: root, transport: IdleTransport())
        let library = LibraryModel(repository: repository)
        XCTAssertNil(library.uploadTarget)

        library.displayedBrowserCollection = .library(.personal)
        XCTAssertEqual(library.uploadTarget?.title, "Personal Library")
        XCTAssertEqual(library.uploadTarget?.destination, .timeline(.personal))

        library.displayedBrowserCollection = .library(.shared)
        XCTAssertEqual(library.uploadTarget?.destination, .timeline(.shared))

        library.displayedBrowserCollection = .folder(7, space: .personal)
        XCTAssertNil(library.uploadTarget, "A folder is offered once its name is known")
        library.displayedFolderName = "Trips"
        XCTAssertEqual(library.uploadTarget, UploadTarget(destination: .folder(7, space: .personal), title: "“Trips”", activityName: "Trips"))

        for collection: PhotoCollectionDescriptor in [.favorites(.personal), .recentlyAdded, .person(1, space: .personal),
                                                      .place(1, space: .personal), .album(5)] {
            library.displayedBrowserCollection = collection
            XCTAssertNil(library.uploadTarget, "\(collection.rawValue) takes no uploads from the menu")
        }

        // A view that only stacks takes what its source takes.
        func showStacked(_ source: PhotoCollectionDescriptor) {
            let stacked = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: source.contentScope)
            library.registerSessionCollection(stacked, snapshot: TimelineSnapshot(sections: []), source: source, onlyStacks: true)
            library.displayedBrowserCollection = stacked
        }
        showStacked(.folder(7, space: .personal))
        XCTAssertEqual(library.uploadTarget?.destination, .folder(7, space: .personal))
        showStacked(.library(.shared))
        XCTAssertEqual(library.uploadTarget?.destination, .timeline(.shared))
        let map = PhotoCollectionDescriptor.mapFilter(UUID(), space: .personal)
        library.registerSessionCollection(map, snapshot: TimelineSnapshot(sections: []), source: .library(.personal))
        for source in [.favorites(.personal), map] {
            showStacked(source)
            XCTAssertNil(library.uploadTarget, "stacked \(source.rawValue) takes no uploads from the menu")
        }
    }

    /// The folder chosen in Settings takes a library's uploads, stacked or not, and nothing else's.
    func testChosenFolderTakesOnlyItsLibrarysUploads() throws {
        let root = temporaryTestRoot("UploadFolder")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "UploadFolder.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    cacheRoot: root, transport: IdleTransport())
        let library = LibraryModel(repository: repository)
        library.uploadFolders = UploadFolderStore(defaults: defaults)
        library.setUploadFolder(UploadFolder(id: 12, path: "/Camera/Inbox"), for: .personal)

        library.displayedBrowserCollection = .library(.personal)
        let chosen = UploadTarget(destination: .folder(12, space: .personal), title: "Personal Library", activityName: "Inbox")
        XCTAssertEqual(library.uploadTarget, chosen)
        let stacked = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: PhotoCollectionDescriptor.library(.personal).contentScope)
        library.registerSessionCollection(stacked, snapshot: TimelineSnapshot(sections: []), source: .library(.personal), onlyStacks: true)
        library.displayedBrowserCollection = stacked
        XCTAssertEqual(library.uploadTarget, chosen)
        XCTAssertEqual(library.uploadDrop(on: .library(.personal))?.destination, chosen.destination)

        XCTAssertEqual(library.uploadDrop(on: .library(.shared))?.destination, .timeline(.shared))
        XCTAssertEqual(library.uploadDrop(on: .folder(7, space: .personal))?.destination, .folder(7, space: .personal))
        XCTAssertEqual(library.uploadDrop(on: .album(5))?.destination, .album(5))

        let reopened = UploadFolderStore(defaults: defaults)
        XCTAssertEqual(reopened.folder(for: .personal, namespace: repository.namespace)?.path, "/Camera/Inbox")
        XCTAssertNil(reopened.folder(for: .personal, namespace: "another account"))
        library.setUploadFolder(nil, for: .personal)
        XCTAssertEqual(library.uploadTarget?.destination, .timeline(.personal))
    }

    func testFolderTreeOpensAtTheChosenFolder() async throws {
        let root = temporaryTestRoot("FolderTree")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    cacheRoot: root, transport: FolderTransport())
        let tree = FolderTreeModel(space: .personal, repository: repository)
        let selected = await tree.open(revealing: "/Trips/2024")
        XCTAssertEqual(selected, 4)
        XCTAssertEqual(tree.rows.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(tree.rows.map(\.depth), [0, 1, 1, 2])
        XCTAssertEqual(tree.folder(4)?.name, "/Trips/2024")
        tree.collapse(3)
        XCTAssertEqual(tree.rows.map(\.id), [1, 2, 3])
        await tree.expand(2)
        XCTAssertFalse(tree.canExpand(2), "A folder read as empty has nothing to expand")

        let missing = FolderTreeModel(space: .personal, repository: repository)
        let none = await missing.open(revealing: "/Trips/Deleted")
        XCTAssertNil(none)
        XCTAssertNil(missing.error)
    }
}
