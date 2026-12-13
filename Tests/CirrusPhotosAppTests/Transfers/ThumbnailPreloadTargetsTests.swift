import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

/// Personal Library has one day; Shared Library answers its timeline with API 801, as the NAS
/// does when Shared Space is turned off or the account has folder-only access.
private actor DeniedSharedTransport: TestPhotosTransport {
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        guard collection == .library(.personal) else { throw SynologyAPIError.api(801) }
        return try CollectionDayCatalog(days: [CollectionDayCount(day: CaptureDay(year: 2024, month: 1, day: 1), count: 3)],
                                        completeness: .complete)
    }
}

@MainActor
final class ThumbnailPreloadTargetsTests: XCTestCase {
    /// A refused Shared Library settles the targets with Personal Library only.
    func testDeniedSharedSpaceSettlesWithPersonalLibraryOnly() async throws {
        let root = temporaryTestRoot("ThumbnailPreloadTargets")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    cacheRoot: root, transport: DeniedSharedTransport())
        let library = LibraryModel(repository: repository)
        library.ensureCollectionLoaded(.library(.personal))
        library.ensureCollectionLoaded(.library(.shared))
        let settled = await waitUntil {
            library.timelineVerified(for: .library(.personal)) && library.timelineDenied(for: .library(.shared))
        }
        XCTAssertTrue(settled)

        let targets = ThumbnailPreloadTargets(library: library, includesSharedSpace: true)
        XCTAssertTrue(targets.verified)
        XCTAssertTrue(targets.sharedSpaceDenied)
        XCTAssertEqual(targets.targets.map(\.collection), [.library(.personal)])
        XCTAssertEqual(targets.estimate(ThumbnailDaySelection(earliest: "2024-01-01", latest: "2024-01-01")), 3)
    }
}
