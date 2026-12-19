import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

private actor IdleTransport: TestPhotosTransport {}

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
}
