import Foundation
import XCTest
@testable import SynologyAPI

final class JSONRequestTests: XCTestCase {
    private func client(reply: String) async throws -> (SynologyClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [JSONRequestProtocol.self]
        let session = URLSession(configuration: configuration)
        let client = SynologyClient(baseURL: URL(string: "https://\(reply).test")!, session: session)
        try await client.login(credentials: .init(username: "fixture", password: "fixture"))
        return (client, session)
    }

    func testBoundedAndUnboundedRequestsKeepHeadersFormEncodingAndRoutes() async throws {
        let (client, session) = try await client(reply: "valid")
        defer { session.invalidateAndCancel() }
        let albums = try await client.albums()
        XCTAssertTrue(albums.isEmpty)
        let cursor = try await client.diffVersion(space: .shared)
        XCTAssertEqual(cursor, DiffCursor(diffVersion: 7, versionTime: 9))
    }

    func testBoundedAndUnboundedErrorsKeepTheirTypes() async throws {
        for (reply, expected) in [("http", SynologyAPIError.http(503)), ("malformed", .invalidResponse), ("api", .api(105))] {
            let (client, session) = try await client(reply: reply)
            defer { session.invalidateAndCancel() }
            for bounded in [false, true] {
                do {
                    if bounded { _ = try await client.diffVersion(space: .personal) }
                    else { _ = try await client.albums() }
                    XCTFail("Expected \(reply) failure")
                } catch let error as SynologyAPIError {
                    XCTAssertEqual(error, expected)
                }
            }
        }
    }

    func testDiffResponseLimitAcceptsExactSizeAndRejectsHeaderOrStreamingOverflow() async throws {
        for reply in ["exact", "headeroverflow", "streamoverflow"] {
            let (client, session) = try await client(reply: reply)
            defer { session.invalidateAndCancel() }
            do {
                let cursor = try await client.diffVersion(space: .personal)
                XCTAssertEqual(reply, "exact")
                XCTAssertEqual(cursor, DiffCursor(diffVersion: 7, versionTime: 9))
            } catch SynologyAPIError.responseTooLarge(let limit) {
                XCTAssertNotEqual(reply, "exact")
                XCTAssertEqual(limit, 4 * 1_024 * 1_024)
            }
        }
    }
}

private final class JSONRequestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 30)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded; charset=UTF-8")
        if request.url!.path == "/webapi/entry.cgi" {
            XCTAssertNil(request.value(forHTTPHeaderField: "X-SYNO-TOKEN"))
            respond(Data(#"{"success":true,"data":{"sid":"session+&","synotoken":"fixture-token"}}"#.utf8))
            return
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SYNO-TOKEN"), "fixture-token")
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let form = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(form.contains("_sid=session%2B%26"))
        if form.contains("method=get_version") {
            let api = request.url!.host == "valid.test" ? "SYNO.FotoTeam.Browse.Diff" : "SYNO.Foto.Browse.Diff"
            XCTAssertEqual(request.url!.path, "/webapi/entry.cgi/" + api)
            XCTAssertTrue(form.contains("version=7"))
        } else {
            XCTAssertEqual(request.url!.path, "/webapi/entry.cgi/SYNO.Foto.Browse.NormalAlbum")
            XCTAssertTrue(form.contains("method=list"))
        }
        var payload = Data(#"{"success":true,"data":{"list":[],"diff_version":7,"version_time":9}}"#.utf8)
        switch request.url!.host!.split(separator: ".").first! {
        case "http": respond(Data(), status: 503)
        case "malformed": respond(Data("{".utf8))
        case "api": respond(Data(#"{"success":false,"error":{"code":105}}"#.utf8))
        case "headeroverflow": respond(payload, headers: ["Content-Length": String(4 * 1_024 * 1_024 + 1)])
        case "exact", "streamoverflow":
            let count = 4 * 1_024 * 1_024 + (request.url!.host == "streamoverflow.test" ? 1 : 0)
            payload.append(Data(repeating: 0x20, count: count - payload.count))
            respond(payload)
        default: respond(payload)
        }
    }

    private func respond(_ body: Data, status: Int = 200, headers: [String: String] = [:]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
