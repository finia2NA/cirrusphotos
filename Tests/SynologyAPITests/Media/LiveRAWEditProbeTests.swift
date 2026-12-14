import CryptoKit
import Foundation
import XCTest
@testable import SynologyAPI

/// Opt-in probe of edits on camera RAW items on the disposable account: whether favorite,
/// rating, tags and rotation are accepted, what rotation changes, and whether it rewrites the
/// original. Every change is reverted. A runner sets `RUN_LIVE_RAW_EDIT_PROBE=1` and
/// `LIVE_ENV_FILE` to the disposable account's environment file. It prints only IDs,
/// extensions, field values, digests and error codes.
final class LiveRAWEditProbeTests: XCTestCase {
    func testRAWEditsAgainstLiveNAS() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_LIVE_RAW_EDIT_PROBE"] == "1", let path = environment["LIVE_ENV_FILE"] else {
            throw XCTSkip("Set RUN_LIVE_RAW_EDIT_PROBE=1 and LIVE_ENV_FILE.")
        }
        let credentials = try CredentialStore.credentials(from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard credentials.username.lowercased() == "phototest" else { throw XCTSkip("Runs only on the disposable account.") }
        let client = try SynologyClient(credentials: credentials)
        do { try await client.login(credentials: credentials) } catch {
            return XCTFail("PROBE login failed: \(Self.describe(error))")
        }
        var raws: [PhotoItem] = []
        var offset = 0
        while offset < 5_000 {
            let batch = try await client.readPersonalInventoryBatch(offset: offset, limit: 500)
            raws += batch.filter(\.isRAW)
            if batch.count < 500 { break }
            offset += 500
        }
        print("PROBE RAW items found: \(raws.count)")
        guard !raws.isEmpty else { return XCTFail("PROBE found no RAW item on the account") }
        for raw in raws.prefix(2) { try await probe(raw.id, client: client) }
    }

    private func probe(_ id: Int64, client: SynologyClient) async throws {
        let before = try await state(id, client: client, label: "initial")
        let digestBefore = try await originalDigest(before, client: client)
        print("PROBE \(id) original digest=\(digestBefore)")

        let favorite = before.isFavorite
        await attempt("\(id) favorite=\(!favorite)") { try await client.setFavorite(itemIDs: [id], favorite: !favorite, space: .personal) }
        _ = try await state(id, client: client, label: "after favorite")
        await attempt("\(id) restore favorite") { try await client.setFavorite(itemIDs: [id], favorite: favorite, space: .personal) }

        let rating = before.additional?.rating ?? 0
        await attempt("\(id) rating=\(rating == 3 ? 4 : 3)") { try await client.setRating(itemIDs: [id], rating: rating == 3 ? 4 : 3, space: .personal) }
        _ = try await state(id, client: client, label: "after rating")
        await attempt("\(id) restore rating") { try await client.setRating(itemIDs: [id], rating: rating, space: .personal) }

        do {
            let tag = try await client.createTag(name: "probe-\(UUID().uuidString.prefix(8))", space: .personal)
            await attempt("\(id) add tag") { try await client.addTags([tag.id], toItems: [id], space: .personal) }
            _ = try await state(id, client: client, label: "after tag")
            await attempt("\(id) remove tag") { try await client.removeTags([tag.id], fromItems: [id], space: .personal) }
        } catch {
            print("PROBE \(id) create tag threw \(Self.describe(error))")
        }

        await attempt("\(id) rotate clockwise") { try await client.rotate(itemIDs: [id], direction: .clockwise, space: .personal) }
        let rotated = try await state(id, client: client, label: "after rotate")
        let digestRotated = try await originalDigest(rotated, client: client)
        print("PROBE \(id) original digest after rotate=\(digestRotated) changed=\(digestRotated != digestBefore)")
        await attempt("\(id) rotate back") { try await client.rotate(itemIDs: [id], direction: .counterClockwise, space: .personal) }
        let restored = try await state(id, client: client, label: "after rotate back")
        let digestRestored = try await originalDigest(restored, client: client)
        print("PROBE \(id) original digest after rotate back=\(digestRestored) equalsInitial=\(digestRestored == digestBefore)")
    }

    private func state(_ id: Int64, client: SynologyClient, label: String) async throws -> PhotoItem {
        guard let item = try await client.items(ids: [id], space: .personal).first else {
            throw SynologyAPIError.invalidResponse
        }
        let additional = item.additional
        let resolution = additional?.resolution.map { "\($0.width)x\($0.height)" } ?? "nil"
        let ext = item.filename.map { URL(fileURLWithPath: $0).pathExtension } ?? "?"
        print("PROBE \(id) \(label): ext=\(ext) type=\(item.type) favorite=\(item.isFavorite) rating=\(additional?.rating ?? -1) "
              + "tags=\(additional?.tags?.count ?? -1) orientation=\(additional?.orientation ?? -1) "
              + "orientation_original=\(additional?.orientationOriginal ?? -1) resolution=\(resolution) "
              + "unit=\(additional?.thumbnail?.unitID ?? -1) cache_key_changed_from_unit=\(additional?.thumbnail?.cacheKey.split(separator: "_").last ?? "nil")")
        return item
    }

    private func originalDigest(_ item: PhotoItem, client: SynologyClient) async throws -> String {
        guard let resource = FullImageResource(item, scope: .space(.personal)) else { return "no-resource" }
        do {
            let response = try await client.fullImage(resource, etag: nil, lastModified: nil)
            guard let data = response.data else { return "no-data" }
            return SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined() + " bytes=\(data.count)"
        } catch {
            return "error \(Self.describe(error))"
        }
    }

    private func attempt(_ label: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            print("PROBE \(label): ok")
        } catch {
            print("PROBE \(label): threw \(Self.describe(error))")
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let error as SynologyAPIError:
            if case .unsupported(let message) = error { return "unsupported(\(message))" }
            return error.diagnosticCode
        case let error as URLError: return "URLError(\(error.code.rawValue))"
        default: return String(describing: type(of: error))
        }
    }
}
