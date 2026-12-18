import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

private actor PlacesCacheTransport: TestPhotosTransport {
    var offline = false
    var calls = 0
    func setOffline() { offline = true }
    func collectionIndex(_ kind: CollectionIndexKind, space: PhotoSpace) async throws -> [CollectionIndexEntry] {
        guard kind == .place else { throw UnexpectedTransportCall("collectionIndex") }
        calls += 1
        if offline { throw TestFailure("Offline") }
        return [try CollectionIndexEntry.decoder(for: .place).decode(CollectionIndexEntry.self, from: Data(
            #"{"id":862,"name":"Schulensee, Molfsee","item_count":4,"first_level":"Molfsee","second_level":"Schulensee","country":"Germany","country_id":1,"additional":{}}"#.utf8))]
    }
}

final class PlacesCacheTests: XCTestCase {
    private func placeNames(_ id: Int64, _ repository: CachedPhotosRepository) async -> [String?] {
        var names: [String?] = []
        for await name in await repository.placeNames(id, space: .personal) { names.append(name) }
        return names
    }

    func testPlaceNameUsesCachedIndexOfflineAndUnknownPlacesResolveToNil() async throws {
        let root = temporaryTestRoot("places-cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = SynologyCredentials(username: "fixture", password: "fixture")
        let transport = PlacesCacheTransport()
        let first = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: transport)
        let name = await placeNames(862, first)
        XCTAssertEqual(name, ["Schulensee, Molfsee"])
        let unknown = await placeNames(1, first)
        XCTAssertEqual(unknown, [nil])
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
        let offline = PlacesCacheTransport()
        await offline.setOffline()
        let second = try CachedPhotosRepository(credentials: credentials, cacheRoot: root, transport: offline)
        let cached = await placeNames(862, second)
        XCTAssertEqual(cached, ["Schulensee, Molfsee"])
    }
}
