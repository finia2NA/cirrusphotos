import Foundation
import XCTest
import SynologyAPI
@testable import PhotoCache

/// Holds the sign-in until the test releases it; a cancelled sign-in throws.
private actor HeldLoginTransport: TestPhotosTransport {
    let login = TestReleaseGate<Bool>()
    private(set) var logins = 0
    private(set) var cancelledLogins = 0
    private(set) var downloads = 0
    private(set) var uploads = 0

    func login(credentials: SynologyCredentials) async throws {
        logins += 1
        do { try await login.wait(for: true) } catch { cancelledLogins += 1; throw error }
    }
    func downloadPhotos(itemIDs: [Int64], kind: PhotoDownloadKind, space: PhotoSpace,
                        progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoDownloadResponse {
        downloads += 1
        return PhotoDownloadResponse(temporaryURL: URL(fileURLWithPath: "/fixture.jpg"), filename: "fixture.jpg")
    }
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog {
        try CollectionDayCatalog(days: [], completeness: .complete)
    }
    func uploadPhoto(at url: URL, destination: PhotoUploadDestination,
                     progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoUploadResult {
        uploads += 1
        return try JSONDecoder().decode(PhotoUploadResult.self, from: Data(#"{"action":"new","id":1,"unit_id":2}"#.utf8))
    }
}

final class TransferSignInTests: XCTestCase, @unchecked Sendable {
    private let section = TimelineSection(offset: 0, limit: 1, list: [TimelineDay(year: 2024, month: 1, day: 1, itemCount: 1)])

    /// A repository with a registered one-item filter whose page is cached.
    private func fixture(_ transport: HeldLoginTransport, root: URL) async throws -> (CachedPhotosRepository, PhotoCollectionDescriptor) {
        let repository = try CachedPhotosRepository(credentials: .init(username: "fixture", password: "unused"), cacheRoot: root, transport: transport)
        let photo = try JSONDecoder().decode(PhotoItem.self, from: Data(#"{"id":1,"filename":"a.jpg","time":1704067200,"type":"photo"}"#.utf8))
        try await seedMetadataPage([photo], section: section, repository: repository)
        let snapshot = TimelineSnapshot(sections: [section])
        let filter = PhotoCollectionDescriptor.libraryFilter(UUID(), scope: .space(.personal))
        try await repository.registerLibraryFilter(.init(descriptor: filter, snapshot: snapshot,
            referencesBySection: [[.init(sourceSectionIndex: 0, sourcePageOffset: 0, itemID: 1)]],
            filter: LibraryFilter(), revision: 1, sourceFingerprint: LibraryIndex(snapshot: snapshot).fingerprint,
            sourceCollection: .library(.personal)))
        return (repository, filter)
    }

    private func readCachedPage(_ repository: CachedPhotosRepository, _ filter: PhotoCollectionDescriptor) async {
        for await _ in await repository.page(section, collection: filter, allowNetwork: false) {}
        // The stream ends before its producer's cleanup runs.
        let cleaned = await waitUntil { await repository.metadata.directSubscribers.isEmpty }
        XCTAssertTrue(cleaned)
    }

    func testFinishingACachedReadKeepsTheSignInADownloadWaitsFor() async throws {
        let root = temporaryTestRoot("download-sign-in"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = HeldLoginTransport()
        let (repository, filter) = try await fixture(transport, root: root)
        let download = Task { try await repository.downloadPhotos(itemIDs: [1], kind: .original, collection: .library(.personal)) { _ in } }
        let started = await waitUntil { await transport.logins == 1 }
        XCTAssertTrue(started)
        await readCachedPage(repository, filter)
        await transport.login.release(true)
        do { _ = try await download.value } catch { XCTFail("The download must not be cancelled: \(error)") }
        let counts = await (transport.logins, transport.cancelledLogins, transport.downloads)
        XCTAssertEqual(counts.0, 1); XCTAssertEqual(counts.1, 0); XCTAssertEqual(counts.2, 1)
    }

    func testFinishingACachedReadKeepsTheSignInAnUploadWaitsFor() async throws {
        let root = temporaryTestRoot("upload-sign-in"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = HeldLoginTransport()
        let (repository, filter) = try await fixture(transport, root: root)
        let upload = Task { try await repository.uploadPhoto(at: URL(fileURLWithPath: "/a.jpg"), destination: .timeline(.personal)) { _ in } }
        let started = await waitUntil { await transport.logins == 1 }
        XCTAssertTrue(started)
        await readCachedPage(repository, filter)
        await transport.login.release(true)
        do { _ = try await upload.value } catch { XCTFail("The upload must not be cancelled: \(error)") }
        let counts = await (transport.cancelledLogins, transport.uploads)
        XCTAssertEqual(counts.0, 0); XCTAssertEqual(counts.1, 1)
    }

    func testSignInIsCancelledOnceItsLastTransferIsCancelled() async throws {
        let root = temporaryTestRoot("last-transfer"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = HeldLoginTransport()
        let (repository, _) = try await fixture(transport, root: root)
        func download() -> Task<PhotoDownloadResponse, any Error> {
            Task { try await repository.downloadPhotos(itemIDs: [1], kind: .original, collection: .library(.personal)) { _ in } }
        }
        let first = download(), second = download()
        let started = await waitUntil { await transport.logins == 1 }
        XCTAssertTrue(started)
        let bothWait = await waitUntil { await repository.authenticationState.waiters.count == 2 }
        XCTAssertTrue(bothWait)
        first.cancel()
        let firstLeft = await waitUntil { await repository.authenticationState.waiters.count == 1 }
        XCTAssertTrue(firstLeft)
        let attempt = await repository.authenticationState.attempt
        XCTAssertNotNil(attempt, "The second download still needs the sign-in")
        second.cancel()
        let cancelled = await waitUntil(timeout: .seconds(2)) { await transport.cancelledLogins == 1 }
        XCTAssertTrue(cancelled)
        await transport.login.release(true)
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        }
    }
}
