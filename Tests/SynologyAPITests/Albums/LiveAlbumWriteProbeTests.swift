import Foundation
import XCTest
@testable import SynologyAPI

/// Opt-in probe of album write semantics on the disposable account: whether adding an
/// existing member fails or duplicates it, and whether `album(id:)` right after a write
/// already reports the list row's count and version. It creates its own album and always
/// deletes it. A runner sets `RUN_LIVE_ALBUM_WRITE_PROBE=1` and `LIVE_ENV_FILE` to the
/// disposable account's environment file. It prints only IDs, counts, versions and error codes.
final class LiveAlbumWriteProbeTests: XCTestCase {
    func testAlbumWriteSemanticsAgainstLiveNAS() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_LIVE_ALBUM_WRITE_PROBE"] == "1", let path = environment["LIVE_ENV_FILE"] else {
            throw XCTSkip("Set RUN_LIVE_ALBUM_WRITE_PROBE=1 and LIVE_ENV_FILE.")
        }
        let credentials = try CredentialStore.credentials(from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard credentials.username.lowercased() == "phototest" else { throw XCTSkip("Runs only on the disposable account.") }
        let client = try SynologyClient(credentials: credentials)
        do { try await client.login(credentials: credentials) } catch {
            return XCTFail("PROBE login failed: \(Self.describe(error))")
        }
        let inventory = try await client.readPersonalInventoryBatch(offset: 0, limit: 20)
        let ids = Array(NSOrderedSet(array: inventory.map(\.id))) as? [Int64] ?? []
        guard ids.count >= 2 else { return XCTFail("PROBE needs two personal items, found \(ids.count)") }
        let a = ids[0], b = ids[1]
        let created = try await client.createAlbum(name: "probe-\(UUID().uuidString)", itemIDs: [a])
        print("PROBE album=\(created.id) A=\(a) B=\(b) create: count=\(created.itemCount) version=\(String(describing: created.version))")

        var failure: Error?
        do {
            try await snapshot("created", client: client, id: created.id, watch: [a, b])
            try await write("add [A]", snapshot: "add-existing", client: client, id: created.id, watch: [a, b]) {
                try await client.addItems([a], toAlbum: created.id)
            }
            try await write("add [A, B]", snapshot: "add-mixed", client: client, id: created.id, watch: [a, b]) {
                try await client.addItems([a, b], toAlbum: created.id)
            }
            try await write("rename", snapshot: "rename", client: client, id: created.id, watch: [a, b]) {
                try await client.renameAlbum(id: created.id, name: "probe-renamed-\(UUID().uuidString)")
            }
            try await write("remove [B]", snapshot: "remove", client: client, id: created.id, watch: [a, b]) {
                try await client.removeItems([b], fromAlbum: created.id)
            }
            try await Task.sleep(for: .seconds(5))
            try await snapshot("remove+5s", client: client, id: created.id, watch: [a, b])
        } catch {
            failure = error
            print("PROBE failed: \(Self.describe(error))")
        }

        do {
            try await client.deleteAlbum(id: created.id)
            let remaining = try await client.albums().contains { $0.id == created.id }
            print("PROBE cleanup: deleted album \(created.id), still listed=\(remaining)")
            XCTAssertFalse(remaining)
        } catch {
            XCTFail("PROBE cleanup failed for album \(created.id): \(Self.describe(error))")
        }
        if let failure { throw failure }
    }

    private func write(_ label: String, snapshot name: String, client: SynologyClient, id: Int64, watch: [Int64],
                       _ body: () async throws -> Void) async throws {
        do {
            try await body()
            print("PROBE \(label): ok")
        } catch {
            print("PROBE \(label): threw \(Self.describe(error))")
        }
        try await snapshot(name, client: client, id: id, watch: watch)
    }

    private func snapshot(_ label: String, client: SynologyClient, id: Int64, watch: [Int64]) async throws {
        let got = try await client.album(id: id)
        let row = try await client.albums().first { $0.id == id }
        let catalog = try await client.readAlbumCatalogBatch(albumID: id, offset: 0, limit: 100)
        let copies = watch.map { member in "\(member)x\(catalog.filter { $0.id == member }.count)" }
        let differing = row.map { Self.differingFields(got, $0) } ?? ["row missing"]
        print("PROBE \(label): get count=\(got.itemCount) version=\(String(describing: got.version)); "
              + "list count=\(row.map { String($0.itemCount) } ?? "-") version=\(String(describing: row?.version)); "
              + "get==row: \(row == got) differing=\(differing); catalog entries=\(catalog.count) copies=\(copies)")
    }

    private static func differingFields(_ lhs: AlbumSummary, _ rhs: AlbumSummary) -> [String] {
        let left = Mirror(reflecting: lhs).children, right = Mirror(reflecting: rhs).children
        return zip(left, right).compactMap { pair in
            String(describing: pair.0.value) == String(describing: pair.1.value) ? nil : pair.0.label ?? "?"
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
