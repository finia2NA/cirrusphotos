import Foundation
import XCTest
@testable import SynologyAPI

/// Opt-in, read-only probe on the disposable account: which file types the NAS serves as a
/// compressed JPEG download. A runner sets `RUN_LIVE_COMPRESSED_JPEG_PROBE=1` and
/// `LIVE_ENV_FILE` to the disposable account's environment file. It prints only IDs,
/// extensions, byte counts, leading bytes and error codes.
final class LiveCompressedJPEGProbeTests: XCTestCase {
    func testCompressedJPEGByFileTypeAgainstLiveNAS() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_LIVE_COMPRESSED_JPEG_PROBE"] == "1", let path = environment["LIVE_ENV_FILE"] else {
            throw XCTSkip("Set RUN_LIVE_COMPRESSED_JPEG_PROBE=1 and LIVE_ENV_FILE.")
        }
        let credentials = try CredentialStore.credentials(from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard credentials.username.lowercased() == "phototest" else { throw XCTSkip("Runs only on the disposable account.") }
        let client = try SynologyClient(credentials: credentials)
        do { try await client.login(credentials: credentials) } catch {
            return XCTFail("PROBE login failed: \(error)")
        }
        var byExtension: [String: [PhotoItem]] = [:]
        var offset = 0
        while offset < 20_000 {
            let batch = try await client.readPersonalInventoryBatch(offset: offset, limit: 500)
            for item in batch {
                let ext = URL(fileURLWithPath: item.filename ?? "").pathExtension.lowercased()
                byExtension[ext, default: []].append(item)
            }
            if batch.count < 500 { break }
            offset += 500
        }
        print("PROBE extensions: " + byExtension.keys.sorted().map { "\($0)=\(byExtension[$0]!.count)" }.joined(separator: " "))
        for ext in byExtension.keys.sorted() {
            for item in byExtension[ext]!.prefix(2) {
                await probe(item, ext: ext, client: client)
            }
        }
    }

    /// Uploads each file of `PROBE_UPLOAD_DIR` (synthetic images), asks for its compressed
    /// JPEG and deletes the uploads.
    func testCompressedJPEGOfUploadedTypesAgainstLiveNAS() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_LIVE_COMPRESSED_JPEG_PROBE"] == "1", let path = environment["LIVE_ENV_FILE"],
              let directory = environment["PROBE_UPLOAD_DIR"] else {
            throw XCTSkip("Set RUN_LIVE_COMPRESSED_JPEG_PROBE=1, LIVE_ENV_FILE and PROBE_UPLOAD_DIR.")
        }
        let credentials = try CredentialStore.credentials(from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard credentials.username.lowercased() == "phototest" else { throw XCTSkip("Runs only on the disposable account.") }
        let client = try SynologyClient(credentials: credentials)
        try await client.login(credentials: credentials)
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: directory), includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var uploaded: [(Int64, String)] = []
        for file in files {
            let ext = file.pathExtension.lowercased()
            do {
                let result = try await client.uploadPhoto(at: file, destination: .timeline(.personal)) { _ in }
                print("PROBE upload .\(ext): \(result.action) id=\(result.id)")
                uploaded.append((result.id, ext))
            } catch {
                print("PROBE upload .\(ext): threw \(Self.describe(error))")
            }
        }
        for (id, ext) in uploaded {
            do {
                let response = try await client.downloadPhotos(itemIDs: [id], kind: .compressedJPEG, space: .personal) { _ in }
                defer { try? FileManager.default.removeItem(at: response.temporaryURL) }
                let data = try Data(contentsOf: response.temporaryURL)
                let name = URL(fileURLWithPath: response.filename).pathExtension.lowercased()
                print("PROBE \(id) .\(ext): ok .\(name) bytes=\(data.count) jpeg=\(data.starts(with: [0xFF, 0xD8, 0xFF]))")
            } catch {
                print("PROBE \(id) .\(ext): threw \(Self.describe(error))")
            }
        }
        if !uploaded.isEmpty {
            do {
                try await client.deleteItems(uploaded.map(\.0), space: .personal)
                print("PROBE deleted \(uploaded.count) uploads")
            } catch { print("PROBE delete threw \(Self.describe(error))") }
        }
    }

    private func probe(_ item: PhotoItem, ext: String, client: SynologyClient) async {
        let label = "\(item.id) .\(ext) type=\(item.type) size=\(item.filesize ?? -1)"
        do {
            let response = try await client.downloadPhotos(itemIDs: [item.id], kind: .compressedJPEG, space: .personal) { _ in }
            defer { try? FileManager.default.removeItem(at: response.temporaryURL) }
            let data = try Data(contentsOf: response.temporaryURL)
            let head = data.prefix(4).map { String(format: "%02X", $0) }.joined()
            let name = URL(fileURLWithPath: response.filename).pathExtension.lowercased()
            print("PROBE \(label): ok .\(name) bytes=\(data.count) head=\(head) jpeg=\(data.starts(with: [0xFF, 0xD8, 0xFF]))")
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
