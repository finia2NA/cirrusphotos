import Foundation
import SynologyAPI
import TransportTestSupport
import XCTest
@testable import PhotoCache

private actor SessionTransport: TestPhotosTransport {
    private(set) var logins = 0
    private(set) var logouts = 0
    private var handler: (@Sendable (SynologyAPIError) -> Void)?

    func login(credentials: SynologyCredentials) async throws { logins += 1 }
    func logout() async { logouts += 1 }
    func onSessionRenewalFailure(_ handler: @escaping @Sendable (SynologyAPIError) -> Void) async {
        self.handler = handler
    }
    func failRenewal(_ error: SynologyAPIError) { handler?(error) }

    private var reachabilityHandler: (@Sendable (Bool) -> Void)?
    func onReachabilityChange(_ handler: @escaping @Sendable (Bool) -> Void) async { reachabilityHandler = handler }
    func report(reachable: Bool) { reachabilityHandler?(reachable) }

    private var renewalHandler: (@Sendable (Bool) async -> Void)?
    func onSessionRenewal(_ handler: @escaping @Sendable (Bool) async -> Void) async { renewalHandler = handler }
    func report(renewing: Bool) async { await renewalHandler?(renewing) }
    private(set) var idleChecks: [Duration] = []
    func renewExpiredSession(idleFor limit: Duration) async { idleChecks.append(limit) }

    private(set) var probes = 0
    var answers = false
    func setAnswers(_ answers: Bool) { self.answers = answers }
    /// Answers like the client: a reply reports the NAS reachable, a transport failure does not.
    func folder(id: Int64, space: PhotoSpace) async throws -> FolderSummary {
        probes += 1
        guard answers else { throw SynologyAPIError.transport("offline") }
        reachabilityHandler?(true)
        return try JSONDecoder().decode(FolderSummary.self, from: Data(#"{"id":1,"parent":0,"name":"/"}"#.utf8))
    }
}

final class RepositoryAccountTests: XCTestCase {
    private func repository(_ transport: SessionTransport, root: URL) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: .init(username: "account", password: "pw"),
                                   baseURL: URL(string: "https://nas.example.test")!,
                                   cacheRoot: root, transport: transport)
    }

    func testRejectedRenewalRequiresSignInAndStopsRequests() async throws {
        let root = temporaryTestRoot("RepositoryAccount")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = SessionTransport()
        let repository = try repository(transport, root: root)
        try await repository.connect()

        await transport.failRenewal(.secondFactorRequired)
        var statuses = await repository.authentication().makeAsyncIterator()
        var status = await statuses.next()
        if status == .signedIn { status = await statuses.next() }
        XCTAssertEqual(status, .needsSignIn(SynologyAPIError.secondFactorRequired.localizedDescription))
        do {
            try await repository.connect()
            XCTFail("A rejected sign-in must not be retried automatically")
        } catch {}
        let logins = await transport.logins
        XCTAssertEqual(logins, 1)
    }

    func testRenewingTheSessionShowsAsSigningIn() async throws {
        let root = temporaryTestRoot("RepositoryAccount")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = SessionTransport()
        let repository = try repository(transport, root: root)
        try await repository.connect()
        var statuses = await repository.authentication().makeAsyncIterator()
        let before = await statuses.next()
        XCTAssertEqual(before, .signedIn)
        await transport.report(renewing: true)
        let during = await statuses.next()
        XCTAssertEqual(during, .loggingIn)
        try await repository.connect()
        await transport.report(renewing: false)
        let after = await statuses.next()
        XCTAssertEqual(after, .signedIn)
        let logins = await transport.logins
        XCTAssertEqual(logins, 1, "the client renews; the repository does not sign in as well")
    }

    func testIdleSessionIsCheckedOnlyWhileSignedIn() async throws {
        let root = temporaryTestRoot("RepositoryAccount")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = SessionTransport()
        let repository = try repository(transport, root: root)
        await repository.renewIdleSession()
        try await repository.connect()
        await repository.renewIdleSession()
        await repository.shutdown()
        await repository.renewIdleSession()
        let checks = await transport.idleChecks
        XCTAssertEqual(checks, [CachedPhotosRepository.idleSessionLimit])
    }

    func testConnectionEpochRisesOnlyWhenTheNASAnswersAgainOrTheNetworkReturns() async throws {
        let root = temporaryTestRoot("RepositoryAccount")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = SessionTransport()
        let repository = try repository(transport, root: root)
        try await repository.connect()
        var epochs = await repository.connectionRestorations().makeAsyncIterator()

        // Reachable while already reachable, and a network return while reachable, change nothing.
        await repository.reachabilityChanged(true)
        await repository.networkPathReturned()
        await repository.reachabilityChanged(false)
        await repository.reachabilityChanged(false)
        await repository.networkPathReturned()
        let afterNetwork = await epochs.next()
        XCTAssertEqual(afterNetwork, 1)
        await repository.reachabilityChanged(true)
        await repository.reachabilityChanged(true)
        let afterAnswer = await epochs.next()
        XCTAssertEqual(afterAnswer, 2)

        // The transport's report reaches the repository through the handler `connect` installs.
        await transport.report(reachable: false)
        await transport.report(reachable: true)
        let reported = await epochs.next()
        XCTAssertEqual(reported, 3)
    }

    func testReachabilityStreamsChangesAndAProbeAsksOnlyWhileUnreachable() async throws {
        let root = temporaryTestRoot("RepositoryAccount")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = SessionTransport()
        let repository = try repository(transport, root: root)
        try await repository.connect()
        var values = await repository.reachability().makeAsyncIterator()
        let initial = await values.next()
        XCTAssertEqual(initial, true)

        await repository.probeReachability()
        let probesWhileReachable = await transport.probes
        XCTAssertEqual(probesWhileReachable, 0, "no probe while the NAS answers")

        await transport.report(reachable: false)
        let lost = await values.next()
        XCTAssertEqual(lost, false)
        await repository.probeReachability()
        let stillLost = await repository.isReachable
        XCTAssertFalse(stillLost)

        await transport.setAnswers(true)
        await repository.probeReachability()
        let returned = await values.next()
        XCTAssertEqual(returned, true)
        let probes = await transport.probes
        XCTAssertEqual(probes, 2)
    }

    func testShutdownEndsTheSessionAndAdmitsNoFurtherWork() async throws {
        let root = temporaryTestRoot("RepositoryAccount")
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = SessionTransport()
        let repository = try repository(transport, root: root)
        try await repository.connect()

        await repository.shutdown()
        await repository.shutdown()
        let logouts = await transport.logouts
        XCTAssertEqual(logouts, 1)
        do {
            try await repository.connect()
            XCTFail("A shut-down repository must not reconnect")
        } catch is CancellationError {}
        await repository.retryAuthentication()
        do {
            try await repository.connect()
            XCTFail("Retry must not reopen a shut-down repository")
        } catch is CancellationError {}
    }

    func testStatusClassification() {
        XCTAssertEqual(CachedPhotosRepository.status(after: SynologyAPIError.api(400)),
                       .needsSignIn(SynologyAPIError.api(400).localizedDescription))
        XCTAssertEqual(CachedPhotosRepository.status(after: SynologyAPIError.untrustedCertificate(sha256: "ab")),
                       .untrustedCertificate(sha256: "ab"))
        XCTAssertEqual(CachedPhotosRepository.status(after: SynologyAPIError.transport("offline")),
                       .unreachable(SynologyAPIError.transport("offline").localizedDescription))
        XCTAssertEqual(CachedPhotosRepository.status(after: SynologyAPIError.api(407)),
                       .failed(SynologyAPIError.api(407).localizedDescription))
    }
}
