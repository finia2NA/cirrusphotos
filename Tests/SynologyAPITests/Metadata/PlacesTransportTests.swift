import Foundation
import XCTest
@testable import SynologyAPI

final class PlacesTransportTests: XCTestCase {
    func testPlacesRequestsAndPlaceCollectionFilter() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlacesFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = SynologyClient(baseURL: URL(string: "https://example.test")!, session: session)
        try await client.login(credentials: .init(username: "test", password: "test"))
        let places = try await client.collectionIndex(.place, space: .personal)
        XCTAssertEqual(places.map(\.id), [862, 19])
        XCTAssertEqual(places.map(\.name), ["Schulensee, Molfsee", "Schulensee, Molfsee"])
        XCTAssertEqual(places.map(\.itemCount), [586, 122])
        XCTAssertEqual(places.first?.thumbnail?.unitID, 148891)
        XCTAssertEqual(try CollectionIndexEntry.decoder(for: .place).decode(CollectionIndexEntry.self, from: JSONEncoder().encode(places[0])), places[0])
        let collection = PhotoCollectionDescriptor.place(862, space: .personal)
        XCTAssertEqual(collection.rawValue, "place:862")
        XCTAssertEqual(PhotoCollectionDescriptor(rawValue: collection.rawValue), collection)
        XCTAssertEqual(CollectionIndexKind.place.collection(862, space: .personal), collection)
        _ = try await client.collectionDayCatalog(collection: collection, initial: false)
        let day = try CaptureDay(year: 2024, month: 1, day: 1)
        _ = try await client.readCollectionBatch(.init(collection: collection, order: .timeline, newestDay: day, oldestDay: day, offset: 0, limit: 10), fields: .fullPage)
    }
}

/// Rows follow the Geocoding `list` shape observed in the web app's Places view.
private final class PlacesFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(contentsOf: buffer.prefix(n)) }
        }
        let query = URLComponents(string: "https://example.test/?" + String(decoding: body, as: UTF8.self))?.queryItems ?? []
        let values = Dictionary(query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, b in b })
        let path = request.url!.path
        let payload: String
        if path.hasSuffix("SYNO.Foto.Browse.Geocoding") {
            XCTAssertEqual(values["version"], "1")
            if values["method"] == "count" { payload = #"{"success":true,"data":{"count":2}}"# }
            else {
                XCTAssertEqual(values["offset"], "0"); XCTAssertEqual(values["additional"], #"["thumbnail"]"#)
                payload = #"""
                {"success":true,"data":{"list":[
                {"additional":{"thumbnail":{"cache_key":"148891_1682777468","m":"ready","preview":"broken","sm":"ready","unit_id":148891,"xl":"ready"}},"country":"Germany","country_id":1,"first_level":"Molfsee","id":862,"item_count":586,"name":"Schulensee, Molfsee","second_level":"Schulensee"},
                {"additional":{},"country":"Germany","country_id":1,"first_level":"Molfsee","id":19,"item_count":122,"name":"Schulensee, Molfsee","second_level":"Schulensee"}]}}
                """#
            }
        } else if path.hasSuffix("SYNO.Foto.Browse.Timeline") {
            XCTAssertEqual(values["geocoding_id"], "862")
            payload = #"{"success":true,"data":{"section":[]}}"#
        } else if path.hasSuffix("SYNO.Foto.Browse.Item") {
            XCTAssertEqual(values["geocoding_id"], "862"); XCTAssertEqual(values["version"], "7")
            payload = #"{"success":true,"data":{"list":[]}}"#
        } else { payload = #"{"success":true,"data":{"sid":"fixture"}}"# }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
