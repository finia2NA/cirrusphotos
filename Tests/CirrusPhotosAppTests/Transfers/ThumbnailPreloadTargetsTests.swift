import Foundation
import XCTest
@testable import PhotoCache
import SynologyAPI
@testable import CirrusPhotosApp

/// Personal Library has one day, unless it fails too; Shared Library fails with the given error.
private actor FailingSharedTransport: TestPhotosTransport {
    let error: SynologyAPIError
    let personalFails: Bool

    init(_ error: SynologyAPIError, personalFails: Bool = false) {
        self.error = error
        self.personalFails = personalFails
    }

    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        guard collection == .library(.personal), !personalFails else { throw error }
        return try CollectionDayCatalog(days: [CollectionDayCount(day: CaptureDay(year: 2024, month: 1, day: 1), count: 3)],
                                        completeness: .complete)
    }
}

@MainActor
final class ThumbnailPreloadTargetsTests: XCTestCase {
    private func library(_ transport: FailingSharedTransport, root: URL) throws -> LibraryModel {
        let repository = try CachedPhotosRepository(credentials: SynologyCredentials(username: "test", password: "unused"),
                                                    cacheRoot: root, transport: transport)
        let library = LibraryModel(repository: repository)
        library.ensureCollectionLoaded(.library(.personal))
        library.ensureCollectionLoaded(.library(.shared))
        return library
    }

    /// A refused Shared Library settles the targets with Personal Library only. The NAS answers
    /// 801 when Shared Space is turned off or the account has folder-only access.
    func testDeniedSharedSpaceSettlesWithPersonalLibraryOnly() async throws {
        let root = temporaryTestRoot("ThumbnailPreloadTargets")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(FailingSharedTransport(.api(801)), root: root)
        let settled = await waitUntil {
            library.timelineVerified(for: .library(.personal)) && library.timelineDenied(for: .library(.shared))
        }
        XCTAssertTrue(settled)

        let targets = ThumbnailPreloadTargets(library: library, includesSharedSpace: true)
        XCTAssertTrue(targets.verified)
        XCTAssertTrue(targets.sharedSpaceDenied)
        XCTAssertNil(targets.sharedSpaceFailure)
        XCTAssertEqual(targets.targets.map(\.collection), [.library(.personal)])
        XCTAssertEqual(targets.estimate(ThumbnailDaySelection(earliest: "2024-01-01", latest: "2024-01-01")), 3)
    }

    /// Any other Shared failure is reported, and leaving Shared Space out makes the targets ready.
    func testFailedSharedSpaceIsReportedAndCanBeLeftOut() async throws {
        let root = temporaryTestRoot("ThumbnailPreloadTargets")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(FailingSharedTransport(.http(500)), root: root)
        let settled = await waitUntil {
            library.timelineVerified(for: .library(.personal)) && library.error(for: .library(.shared)) != nil
        }
        XCTAssertTrue(settled)

        let both = ThumbnailPreloadTargets(library: library, includesSharedSpace: true)
        XCTAssertFalse(both.verified)
        XCTAssertFalse(both.sharedSpaceDenied)
        XCTAssertNotNil(both.sharedSpaceFailure)
        XCTAssertEqual(both.sharedSpaceFailure, library.error(for: .library(.shared)))
        XCTAssertNil(both.personalFailure)

        let personal = ThumbnailPreloadTargets(library: library, includesSharedSpace: false)
        XCTAssertTrue(personal.verified)
        XCTAssertNil(personal.sharedSpaceFailure)
    }

    /// Without Personal Library there is nothing to continue with, so only its failure is reported.
    func testFailedPersonalLibraryIsReported() async throws {
        let root = temporaryTestRoot("ThumbnailPreloadTargets")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(FailingSharedTransport(.http(500), personalFails: true), root: root)
        let settled = await waitUntil {
            library.error(for: .library(.personal)) != nil && library.error(for: .library(.shared)) != nil
        }
        XCTAssertTrue(settled)
        let targets = ThumbnailPreloadTargets(library: library, includesSharedSpace: true)
        XCTAssertNotNil(targets.personalFailure)
        XCTAssertNil(targets.sharedSpaceFailure)
    }
}
