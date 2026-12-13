import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

/// Shared Library answers its timeline with API 801; the account's Shared Space permission is configurable.
private actor SharedAccessTransport: TestPhotosTransport {
    let access: SharedSpaceAccess
    init(access: SharedSpaceAccess) { self.access = access }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        throw SynologyAPIError.api(801)
    }

    func userSettings() async throws -> PhotosUserSettings { PhotosUserSettings(sharedSpaceAccess: access) }
}

@MainActor
final class SharedSpaceAccessTests: XCTestCase {
    private func library(access: SharedSpaceAccess, root: URL) throws -> LibraryModel {
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    cacheRoot: root, transport: SharedAccessTransport(access: access))
        return LibraryModel(repository: repository)
    }

    /// A refused Shared timeline plus no Shared Space permission marks Shared Space unavailable.
    func testNoPermissionMarksSharedSpaceUnavailable() async throws {
        let root = temporaryTestRoot("SharedSpaceAccess")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(access: .noAccess, root: root)
        library.ensureCollectionLoaded(.library(.shared))
        let unavailable = await waitUntil { library.sharedSpaceUnavailable }
        XCTAssertTrue(unavailable)
    }

    /// Folder-only accounts also get 801 for the timeline but keep Shared Space.
    func testFolderOnlyAccessKeepsSharedSpace() async throws {
        let root = temporaryTestRoot("SharedSpaceAccess")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(access: .granted, root: root)
        library.ensureCollectionLoaded(.library(.shared))
        let denied = await waitUntil { library.timelineDenied(for: .library(.shared)) }
        XCTAssertTrue(denied)
        // The check starts with the recorded denial; wait until it has answered.
        let checked = await waitUntil { library.sharedSpaceAccessTask == nil }
        XCTAssertTrue(checked)
        XCTAssertFalse(library.sharedSpaceUnavailable)
    }
}
