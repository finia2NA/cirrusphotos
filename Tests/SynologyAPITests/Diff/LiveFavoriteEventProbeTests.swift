import Foundation
import XCTest
@testable import SynologyAPI

/// Opt-in probe of how `list_user_event` pages favorite events on the disposable account:
/// how many events one response holds, when `has_next` is set, and whether
/// following the returned cursor reaches the rest. It changes the favorites of three items
/// and always restores them. A runner sets `RUN_LIVE_FAVORITE_EVENT_PROBE=1` and
/// `LIVE_ENV_FILE` to the disposable account's environment file. It prints only IDs,
/// cursors, flags and error codes. It also rates one item and creates, edits and deletes
/// one album of its own, restoring the rating.
final class LiveFavoriteEventProbeTests: XCTestCase {
    func testFavoriteEventPagingAgainstLiveNAS() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_LIVE_FAVORITE_EVENT_PROBE"] == "1", let path = environment["LIVE_ENV_FILE"] else {
            throw XCTSkip("Set RUN_LIVE_FAVORITE_EVENT_PROBE=1 and LIVE_ENV_FILE.")
        }
        let credentials = try CredentialStore.credentials(from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard credentials.username.lowercased() == "phototest" else { throw XCTSkip("Runs only on the disposable account.") }
        let client = try SynologyClient(credentials: credentials)
        do { try await client.login(credentials: credentials) } catch {
            return XCTFail("PROBE login failed: \(Self.describe(error))")
        }
        let inventory = try await client.readPersonalInventoryBatch(offset: 0, limit: 20)
        let ids = Array((Array(NSOrderedSet(array: inventory.map(\.id))) as? [Int64] ?? []).prefix(3))
        guard ids.count == 3 else { return XCTFail("PROBE needs three personal items, found \(ids.count)") }
        let original = try await favorites(client, ids)
        let originalRating = try await client.items(ids: [ids[0]], space: .personal).first?.rating
        let (a, b, c) = (ids[0], ids[1], ids[2])
        print("PROBE items A=\(a) B=\(b) C=\(c) original=\(original)")

        var failure: Error?
        do {
            let start = try await client.diffVersion(space: .personal)
            print("PROBE start cursor=\(start.diffVersion)/\(start.versionTime)")
            try await walk("quiet", client, from: start)

            try await client.setFavorite(itemIDs: [a], favorite: !original[a]!, space: .personal)
            try await walk("1 event (A toggled)", client, from: start)

            try await client.setFavorite(itemIDs: [a], favorite: original[a]!, space: .personal)
            try await walk("2 events (A toggled back)", client, from: start)

            try await client.setFavorite(itemIDs: [b], favorite: !original[b]!, space: .personal)
            try await client.setFavorite(itemIDs: [c], favorite: !original[c]!, space: .personal)
            try await walk("4 events (B, C toggled)", client, from: start)

            try await client.setFavorite(itemIDs: [b, c], favorite: true, space: .personal)
            try await walk("multi-ID call [B, C] -> true", client, from: start)

            let ratingBefore = try await client.items(ids: [a], space: .personal).first?.rating ?? 0
            try await client.setRating(itemIDs: [a], rating: ratingBefore == 5 ? 4 : ratingBefore + 1, space: .personal)
            try await walk("after a rating on A", client, from: start)
            try await client.setRating(itemIDs: [a], rating: ratingBefore, space: .personal)

            let album = try await client.createAlbum(name: "probe-\(UUID().uuidString)", itemIDs: [b])
            print("PROBE album=\(album.id)")
            try await client.addItems([c], toAlbum: album.id)
            try await client.removeItems([b], fromAlbum: album.id)
            try await walk("after album create, add, remove", client, from: start)
            try await client.deleteAlbum(id: album.id)
            try await walk("after album delete", client, from: start)

            for back in [Int64(1), 10, 100, 1_000] {
                let older = DiffCursor(diffVersion: start.diffVersion - back, versionTime: start.versionTime)
                do { try await walk("from start - \(back)", client, from: older) }
                catch { print("PROBE from start - \(back): threw \(Self.describe(error))") }
            }

            let latest = try await client.diffVersion(space: .personal)
            print("PROBE latest get_version cursor=\(latest.diffVersion)/\(latest.versionTime)")
            try await walk("from latest get_version", client, from: latest)
            let items = try await client.changes(since: start, space: .personal)
            print("PROBE item feed since start: modify=\(items.modifiedItemIDs) delete=\(items.deletedItemIDs) "
                  + "hasNext=\(items.hasNext) cursor=\(items.cursor.diffVersion)/\(items.cursor.versionTime)")
        } catch {
            failure = error
            print("PROBE failed: \(Self.describe(error))")
        }

        do {
            for id in ids { try await client.setFavorite(itemIDs: [id], favorite: original[id]!, space: .personal) }
            if let rating = originalRating { try await client.setRating(itemIDs: [a], rating: rating, space: .personal) }
            let restored = try await favorites(client, ids)
            let rating = try await client.items(ids: [a], space: .personal).first?.rating
            print("PROBE cleanup: restored=\(restored == original) \(restored) rating A=\(String(describing: rating)) was \(String(describing: originalRating))")
            XCTAssertEqual(rating, originalRating)
            XCTAssertEqual(restored, original)
        } catch {
            XCTFail("PROBE cleanup failed for \(ids): \(Self.describe(error))")
        }
        if let failure { throw failure }
    }

    /// Reads events from `cursor`, following the returned cursor while `has_next` is set.
    private func walk(_ label: String, _ client: SynologyClient, from cursor: DiffCursor) async throws {
        var cursor = cursor
        for page in 1...10 {
            let events = try await client.userEvents(since: cursor)
            let listed = events.favorites.map { "\($0.favorite ? "+" : "-")\($0.itemIDs)" }
            let advanced = events.cursor != cursor
            print("PROBE \(label) page \(page): events=\(listed) hasNext=\(events.hasNext) "
                  + "unsupported=\(events.unsupportedEventTypes) cursor=\(events.cursor.diffVersion)/\(events.cursor.versionTime) "
                  + "advanced=\(advanced)")
            guard events.hasNext, advanced else { return }
            cursor = events.cursor
        }
        print("PROBE \(label): still has_next after 10 pages")
    }

    private func favorites(_ client: SynologyClient, _ ids: [Int64]) async throws -> [Int64: Bool] {
        let items = try await client.items(ids: ids, space: .personal)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.isFavorite) })
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let error as SynologyAPIError: error.diagnosticCode
        case let error as URLError: "URLError(\(error.code.rawValue))"
        default: String(describing: type(of: error))
        }
    }
}
