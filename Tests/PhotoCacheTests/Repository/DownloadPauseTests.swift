import Foundation
import SynologyAPI
import XCTest
@testable import PhotoCache

final class DownloadPauseTests: XCTestCase {
    private let megabyte = 1_000_000

    func testPausesOnlyWhenKeptDataNearsTheLimit() async throws {
        let root = temporaryTestRoot("DownloadPause")
        defer { try? FileManager.default.removeItem(at: root) }
        // 20 MB: no reserve, 1 MB margin.
        let cache = try DiskCache(root: root, budget: 20_000_000)
        try await cache.put("video", kind: .videoSegment, data: Data(count: 10 * megabyte), validatedRun: nil)
        try await cache.put("t1", kind: .thumbnail, data: Data(count: 5 * megabyte), validatedRun: nil)
        // Video would be evicted before thumbnails, so it does not count against the download.
        var paused = try await cache.downloadShouldPause()
        XCTAssertFalse(paused)

        try await cache.put("t2", kind: .thumbnail, data: Data(count: 10 * megabyte), validatedRun: nil)
        paused = try await cache.downloadShouldPause()
        XCTAssertFalse(paused)
        try await cache.put("t3", kind: .thumbnail, data: Data(count: 4 * megabyte), validatedRun: nil)
        paused = try await cache.downloadShouldPause()
        XCTAssertTrue(paused)
        // Pausing evicted no kept thumbnail.
        let t1 = try await cache.get("t1")
        XCTAssertNotNil(t1)

        try await cache.setBudget(40_000_000)
        paused = try await cache.downloadShouldPause()
        XCTAssertFalse(paused)
    }

    func testNoPauseWithRoomAndRepeatedChecksStayInMemory() async throws {
        let root = temporaryTestRoot("DownloadPauseRoom")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try DiskCache(root: root, budget: 100_000_000)
        var paused = try await cache.downloadShouldPause()
        XCTAssertFalse(paused)
        for index in 0..<50 {
            try await cache.put("t\(index)", kind: .thumbnail, data: Data(count: 1_000), validatedRun: nil)
            paused = try await cache.downloadShouldPause()
            XCTAssertFalse(paused)
        }
    }

    private func thumbnail(_ key: String, family: String, _ size: ThumbnailSize) -> ThumbnailCacheIdentity {
        ThumbnailCacheIdentity(key: key, family: family, size: size)
    }

    func testChangingThumbnailQualityMeasuresRoomAgain() async throws {
        let root = temporaryTestRoot("DownloadPauseQuality")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try DiskCache(root: root, budget: 10_000_000)
        try await cache.setConfiguredThumbnailSize(.m)
        let large = thumbnail("large", family: "family", .xl)
        try await cache.put(large.key, kind: .thumbnail, data: Data(count: 9_700_000), validatedRun: nil, thumbnail: large)
        var paused = try await cache.downloadShouldPause()
        XCTAssertFalse(paused, "Large thumbnails make room for medium ones")

        try await cache.setConfiguredThumbnailSize(.xl)
        paused = try await cache.downloadShouldPause()
        XCTAssertTrue(paused, "Large thumbnails are now kept")
    }

    /// The quality changed while another account was open, so this cache opens with ranks for the old one.
    func testReopenedCacheKeepsTheConfiguredThumbnailSize() async throws {
        let root = temporaryTestRoot("ReopenedRetention")
        defer { try? FileManager.default.removeItem(at: root) }
        let large = thumbnail("large", family: "family", .xl)
        let medium = thumbnail("medium", family: "family", .m)
        do {
            let cache = try DiskCache(root: root, budget: 100)
            try await cache.setConfiguredThumbnailSize(.xl)
            for identity in [medium, large] {
                try await cache.put(identity.key, kind: .thumbnail, data: Data(count: 10), validatedRun: nil, thumbnail: identity)
            }
        }

        let reopened = try DiskCache(root: root, budget: 100)
        try await reopened.setConfiguredThumbnailSize(.m)
        try await reopened.setBudget(10)
        let keptMedium = try await reopened.get(medium.key)
        let keptLarge = try await reopened.get(large.key)
        XCTAssertNotNil(keptMedium)
        XCTAssertNil(keptLarge)
    }

    func testReopenedCacheRanksEveryFamilyForTheConfiguredSize() async throws {
        let sizes: [[ThumbnailSize]] = [[.sm], [.m], [.xl], [.sm, .m], [.sm, .xl], [.m, .xl], [.sm, .m, .xl]]
        for old in ThumbnailSize.allCases {
            for new in ThumbnailSize.allCases {
                let root = temporaryTestRoot("RetentionRanks")
                defer { try? FileManager.default.removeItem(at: root) }
                let identities = sizes.enumerated().flatMap { family, sizes in
                    sizes.map { thumbnail("\(family)-\($0.rawValue)", family: "\(family)", $0) }
                }
                let cache = try DiskCache(root: root, budget: 1_000)
                try await cache.setConfiguredThumbnailSize(old)
                for identity in identities {
                    try await cache.put(identity.key, kind: .thumbnail, data: Data(count: 1), validatedRun: nil, thumbnail: identity)
                }
                let expectedRoot = temporaryTestRoot("RetentionRanksExpected")
                defer { try? FileManager.default.removeItem(at: expectedRoot) }
                let expected = try DiskCache(root: expectedRoot, budget: 1_000)
                try await expected.setConfiguredThumbnailSize(new)
                for identity in identities {
                    try await expected.put(identity.key, kind: .thumbnail, data: Data(count: 1), validatedRun: nil, thumbnail: identity)
                }

                let reopened = try DiskCache(root: root, budget: 1_000)
                try await reopened.setConfiguredThumbnailSize(new)
                for identity in identities {
                    let rank = try await reopened.retentionClass(forKey: identity.key)
                    let wanted = try await expected.retentionClass(forKey: identity.key)
                    XCTAssertEqual(rank, wanted, "\(old) to \(new), \(identity.key)")
                }
            }
        }
    }
}
