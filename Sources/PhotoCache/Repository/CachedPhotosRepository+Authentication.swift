import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    /// Each observer receives the latest status immediately, including a previous failure.
    public func authentication() -> AsyncStream<AuthenticationStatus> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            authenticationState.observers[id] = continuation
            continuation.yield(authenticationState.status)
            continuation.onTermination = { @Sendable _ in
                Task { await self.removeAuthenticationObserver(id) }
            }
        }
    }

    /// A rejected sign-in is sticky until the user explicitly retries it. Failing to reach
    /// the NAS is not: the next request starts a new attempt.
    public func retryAuthentication() {
        switch authenticationState.status {
        case .failed, .unreachable, .needsSignIn, .untrustedCertificate: authenticationState.resetAttempt()
        case .notStarted, .loggingIn, .signedIn: break
        }
    }

    /// Whether the account may use Shared Space at all, read from the NAS each call.
    public func sharedSpaceAccess() async throws -> SharedSpaceAccess {
        try await connect()
        let settings = try await client.userSettings()
        userSettingsRead = true
        return settings.sharedSpaceAccess
    }

    private func removeAuthenticationObserver(_ id: UUID) {
        authenticationState.observers.removeValue(forKey: id)
    }

    /// Yields each new connection epoch: the NAS answered again after being unreachable, or
    /// the network path returned while it was. Observers retry media that failed earlier.
    public func connectionRestorations() -> AsyncStream<UInt64> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            authenticationState.connectionObservers[id] = continuation
            continuation.onTermination = { @Sendable _ in
                Task { await self.removeConnectionObserver(id) }
            }
        }
    }

    private func removeConnectionObserver(_ id: UUID) {
        authenticationState.connectionObservers.removeValue(forKey: id)
    }

    /// Whether the NAS answers, starting with the current value. Only changes follow.
    public func reachability() -> AsyncStream<Bool> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            authenticationState.reachabilityObservers[id] = continuation
            continuation.yield(authenticationState.reachable)
            continuation.onTermination = { @Sendable _ in
                Task { await self.removeReachabilityObserver(id) }
            }
        }
    }

    /// False while authenticated requests find the NAS unreachable.
    public var isReachable: Bool { authenticationState.reachable }

    private func removeReachabilityObserver(_ id: UUID) {
        authenticationState.reachabilityObservers.removeValue(forKey: id)
    }

    func reachabilityChanged(_ reachable: Bool) {
        guard !authenticationState.shutDown, reachable != authenticationState.reachable else { return }
        authenticationState.reachable = reachable
        SynologyDiagnostics.authentication.info("NAS reachability changed reachable=\(reachable, privacy: .public)")
        for observer in authenticationState.reachabilityObservers.values { observer.yield(reachable) }
        if reachable { authenticationState.raiseConnectionEpoch() }
    }

    /// While the NAS is unreachable, sends one small request; its answer decides whether
    /// the NAS is reachable again. For work that waits for the NAS when nothing else asks it.
    public func probeReachability() async {
        guard !authenticationState.shutDown, !authenticationState.reachable else { return }
        do {
            try await connect()
            _ = try await client.folder(id: 0, space: .personal)
        } catch {}
    }

    /// The network path returned. While the NAS is unreachable, a new epoch lets failed media
    /// try once more; its result decides whether the NAS is reachable again.
    public func networkPathReturned() {
        guard !authenticationState.shutDown, !authenticationState.reachable else { return }
        authenticationState.raiseConnectionEpoch()
    }

    /// How long the NAS may be silent before `renewIdleSession` asks it; DSM ends idle sessions
    /// after 15 minutes by default.
    static let idleSessionLimit: Duration = .seconds(600)

    /// The user returned to the app. After a long break DSM may have ended the session, so it is
    /// renewed before a photo has to wait for it.
    public func renewIdleSession() async {
        guard !authenticationState.shutDown, authenticationState.connected else { return }
        await client.renewExpiredSession(idleFor: Self.idleSessionLimit)
    }

    /// Requests wait while the client renews the session, as during a first sign-in.
    private func sessionRenewing(_ renewing: Bool) {
        guard !authenticationState.shutDown, authenticationState.connected else { return }
        authenticationState.setStatus(renewing ? .loggingIn : .signedIn)
    }

    func connect() async throws {
        try Task.checkCancellation()
        if authenticationState.shutDown { throw CancellationError() }
        if authenticationState.connected { return }
        switch authenticationState.status {
        case .failed(let message), .needsSignIn(let message):
            throw AuthenticationAttemptError.previousFailure(message)
        case .untrustedCertificate(let fingerprint):
            throw SynologyAPIError.untrustedCertificate(sha256: fingerprint)
        case .notStarted, .loggingIn, .signedIn, .unreachable:
            break
        }
        if !authenticationState.renewalHandlerInstalled {
            authenticationState.renewalHandlerInstalled = true
            await client.onSessionRenewalFailure { [weak self] error in
                Task { await self?.sessionRenewalFailed(error) }
            }
            await client.onSessionRenewal { [weak self] renewing in
                await self?.sessionRenewing(renewing)
            }
            await client.onReachabilityChange { [weak self] reachable in
                Task { await self?.reachabilityChanged(reachable) }
            }
        }
        if authenticationState.task == nil {
            authenticationState.setStatus(.loggingIn)
            authenticationState.attempt = UUID()
            authenticationState.task = Task { try await client.login(credentials: credentials) }
        }
        guard let loginTask = authenticationState.task,
              let attempt = authenticationState.attempt else { throw CancellationError() }
        let waiter = UUID()
        authenticationState.waiters.insert(waiter)
        defer { authenticationState.waiters.remove(waiter) }
        do {
            try await withTaskCancellationHandler {
                try await loginTask.value
            } onCancel: {
                Task { await self.loginWaiterCancelled(waiter) }
            }
            try Task.checkCancellation()
            guard authenticationState.attempt == attempt else { throw CancellationError() }
            authenticationState.connected = true
            authenticationState.setStatus(.signedIn)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) &&
                authenticationState.attempt == attempt && !authenticationState.connected {
                authenticationState.task = nil
                authenticationState.attempt = nil
                authenticationState.setStatus(Self.status(after: error))
            }
            throw error
        }
    }

    /// A cancelled request no longer needs the sign-in, which ends with its last waiter.
    private func loginWaiterCancelled(_ waiter: UUID) {
        guard authenticationState.waiters.remove(waiter) != nil else { return }
        cancelIdleLogin()
    }
}

extension CachedPhotosRepository {
    /// Stops all work for sign-out or an account switch: no NAS request or cache write
    /// is admitted afterwards, running jobs are cancelled and the DSM session is ended.
    /// Observers finish. Idempotent; a new repository serves the next account.
    public func shutdown() async {
        guard !authenticationState.shutDown else { return }
        authenticationState.shutDown = true
        authenticationState.task?.cancel()
        authenticationState.task = nil
        authenticationState.attempt = nil
        authenticationState.connected = false
        for observer in authenticationState.observers.values { observer.finish() }
        authenticationState.observers.removeAll()
        for observer in authenticationState.connectionObservers.values { observer.finish() }
        authenticationState.connectionObservers.removeAll()
        for observer in authenticationState.reachabilityObservers.values { observer.finish() }
        authenticationState.reachabilityObservers.removeAll()
        await stopAllWork()
        await client.logout()
    }

    /// DSM refused to renew an expired session (for example a changed password or a
    /// removed trusted device). Later requests stop until the user signs in again.
    func sessionRenewalFailed(_ error: SynologyAPIError) {
        guard !authenticationState.shutDown else { return }
        authenticationState.connected = false
        authenticationState.task = nil
        authenticationState.attempt = nil
        authenticationState.setStatus(Self.status(after: error))
    }

    static func status(after error: Error) -> AuthenticationStatus {
        guard let error = error as? SynologyAPIError else { return .failed(error.localizedDescription) }
        switch error {
        case .transport:
            return .unreachable(error.localizedDescription)
        case .untrustedCertificate(let fingerprint):
            return .untrustedCertificate(sha256: fingerprint)
        case .secondFactorRequired:
            return .needsSignIn(error.localizedDescription)
        case .api(let code) where [400, 401, 403, 404, 408, 409, 410].contains(code):
            return .needsSignIn(error.localizedDescription)
        default:
            return .failed(error.localizedDescription)
        }
    }
}

private enum AuthenticationAttemptError: LocalizedError {
    case previousFailure(String)
    var errorDescription: String? {
        if case .previousFailure(let message) = self { return message }
        return nil
    }
}
