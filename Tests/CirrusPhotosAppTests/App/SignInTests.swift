import Foundation
import os
import Security
import SynologyAPI
import XCTest
@testable import CirrusPhotosApp

private final class MemorySecrets: AccountSecrets, @unchecked Sendable {
    private let values = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private let failure = OSAllocatedUnfairLock<SecretReadError?>(initialState: nil)
    /// Fails every read with this error until cleared.
    var readFailure: SecretReadError? {
        get { failure.withLock { $0 } }
        set { failure.withLock { $0 = newValue } }
    }
    func read(account: String, item: String) throws(SecretReadError) -> String? {
        if let error = readFailure { throw error }
        return values.withLock { $0["\(account)|\(item)"] }
    }
    func write(_ value: String, account: String, item: String) throws { values.withLock { $0["\(account)|\(item)"] = value } }
    func delete(account: String, item: String) { _ = values.withLock { $0.removeValue(forKey: "\(account)|\(item)") } }
    var count: Int { values.withLock { $0.count } }
}

/// Records each attempted login and answers from a script.
private final class ScriptedLogin: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<(answers: [Result<SignInResult, SynologyAPIError>], seen: [SynologyCredentials])>(
        initialState: ([], []))

    init(_ answers: [Result<SignInResult, SynologyAPIError>]) { state.withLock { $0.answers = answers } }

    var seen: [SynologyCredentials] { state.withLock { $0.seen } }

    func authenticate(_ credentials: SynologyCredentials) throws -> SignInResult {
        try state.withLock { state in
            state.seen.append(credentials)
            return try state.answers.removeFirst().get()
        }
    }
}

@MainActor
final class SignInTests: XCTestCase {
    private func model(_ login: ScriptedLogin, localNetwork: LocalNetworkAccess = .allowed) -> SignInModel {
        let model = SignInModel(authenticate: { try login.authenticate($0) }, checkLocalNetwork: { localNetwork })
        model.server = "nas.example.test"
        model.username = "alice"
        model.password = "secret"
        return model
    }

    func testAccountWithoutSecondFactorSignsInDirectly() async {
        let login = ScriptedLogin([.success(SignInResult(deviceToken: "unused"))])
        let model = model(login)
        let signedIn = await model.submit()
        XCTAssertEqual(signedIn?.account.serverURL.absoluteString, "https://nas.example.test:5001")
        XCTAssertEqual(signedIn?.account.username, "alice")
        XCTAssertNil(signedIn?.deviceToken, "Only a login that proved a code keeps its token")
        XCTAssertEqual(login.seen.first?.secondFactor, SecondFactor.none)
        XCTAssertEqual(login.seen.first?.serverTrust, ServerTrust.system)
    }

    func testCodeStepThenTrustedDevice() async {
        let login = ScriptedLogin([.failure(.secondFactorRequired), .failure(.api(404)),
                                   .success(SignInResult(deviceToken: "device"))])
        let model = model(login)
        let first = await model.submit()
        XCTAssertNil(first)
        XCTAssertEqual(model.step, SignInModel.Step.code)
        XCTAssertFalse(model.canSubmit)

        model.setCode("12 34-56 7")
        XCTAssertEqual(model.code, "123456")
        let rejected = await model.submit()
        XCTAssertNil(rejected)
        XCTAssertEqual(model.step, SignInModel.Step.code)
        XCTAssertEqual(model.code, "")
        XCTAssertNotNil(model.errorMessage)

        model.setCode("654321")
        let signedIn = await model.submit()
        XCTAssertEqual(signedIn?.deviceToken, "device")
        XCTAssertEqual(login.seen.last?.secondFactor, SecondFactor.code("654321"))
    }

    func testUntrustedCertificateIsPinnedOnlyAfterTheUserAccepts() async {
        let login = ScriptedLogin([.failure(.untrustedCertificate(sha256: "abcd")), .success(SignInResult(deviceToken: nil))])
        let model = model(login)
        let first = await model.submit()
        XCTAssertNil(first)
        XCTAssertEqual(model.step, SignInModel.Step.certificate("abcd"))
        XCTAssertEqual(SignInModel.formatted(fingerprint: "abcd"), "AB:CD")
        let signedIn = await model.submit()
        XCTAssertEqual(signedIn?.account.pinnedCertificate, "abcd")
        XCTAssertEqual(login.seen.last?.serverTrust, ServerTrust.pinned(sha256: "abcd"))
    }

    func testBackForgetsAnUnacceptedCertificate() async {
        let login = ScriptedLogin([.failure(.untrustedCertificate(sha256: "abcd"))])
        let model = model(login)
        _ = await model.submit()
        model.back()
        XCTAssertEqual(model.step, SignInModel.Step.credentials)
        XCTAssertEqual(model.server, "nas.example.test")
    }

    func testAccountStoreKeepsSecretsOutOfDefaultsAndForgetsThemOnRemove() throws {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let secrets = MemorySecrets()
        let store = AccountStore(defaults: defaults, secrets: secrets)
        let account = StoredAccount(serverURL: URL(string: "https://nas.example.test:5001")!, username: "alice", pinnedCertificate: "abcd")
        try store.save(account, password: "secret", deviceToken: "device")
        store.setCurrent(account)

        let reloaded = AccountStore(defaults: defaults, secrets: secrets)
        XCTAssertEqual(reloaded.accounts, [account])
        XCTAssertEqual(reloaded.currentAccount, account)
        let credentials = try reloaded.credentials(for: account)
        XCTAssertEqual(credentials.password, "secret")
        XCTAssertEqual(credentials.secondFactor, SecondFactor.deviceToken("device"))
        XCTAssertEqual(credentials.serverTrust, ServerTrust.pinned(sha256: "abcd"))
        let stored = defaults.dictionaryRepresentation().values.map { "\($0)" }.joined()
        XCTAssertFalse(stored.contains("secret"))

        reloaded.remove(account)
        XCTAssertTrue(reloaded.accounts.isEmpty)
        XCTAssertNil(reloaded.currentAccount)
        XCTAssertEqual(secrets.count, 0)
    }

    func testSavingWithoutTokenRemovesAnOldOne() throws {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let secrets = MemorySecrets()
        let store = AccountStore(defaults: defaults, secrets: secrets)
        let account = StoredAccount(serverURL: URL(string: "https://nas.example.test:5001")!, username: "alice")
        try store.save(account, password: "one", deviceToken: "device")
        try store.save(account, password: "two", deviceToken: nil)
        XCTAssertEqual(store.accounts.count, 1)
        XCTAssertEqual(try store.credentials(for: account).secondFactor, SecondFactor.none)
        XCTAssertEqual(try store.credentials(for: account).password, "two")
    }

    func testCertificatePinsForStoredAndEnvironmentAccounts() throws {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let store = AccountStore(defaults: defaults, secrets: MemorySecrets())
        let account = StoredAccount(serverURL: URL(string: "https://nas.example.test:5001")!, username: "alice")
        try store.save(account, password: "secret", deviceToken: nil)
        let pinned = store.pin("abcd", for: account)
        XCTAssertEqual(pinned.pinnedCertificate, "abcd")
        XCTAssertEqual(AccountStore(defaults: defaults, secrets: MemorySecrets()).accounts.first?.pinnedCertificate, "abcd")
        XCTAssertEqual(try store.credentials(for: pinned).serverTrust, ServerTrust.pinned(sha256: "abcd"))

        XCTAssertNil(store.environmentPin(host: "nas.example.test"))
        store.setEnvironmentPin("ef01", host: "NAS.example.test")
        XCTAssertEqual(store.environmentPin(host: "nas.example.test"), "ef01")
    }

    func testKeychainStatusesSeparateDeniedFromMissing() {
        XCTAssertNil(KeychainSecrets.classify(errSecSuccess))
        XCTAssertNil(KeychainSecrets.classify(errSecItemNotFound))
        for status in [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecNoAccessForItem] {
            XCTAssertEqual(KeychainSecrets.classify(status), .accessDenied(status))
        }
        XCTAssertEqual(KeychainSecrets.classify(errSecDecode), .unreadable(errSecDecode))
    }

    func testUndecodableSecretCountsAsMissing() throws {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let secrets = MemorySecrets()
        let store = AccountStore(defaults: defaults, secrets: secrets)
        let account = StoredAccount(serverURL: URL(string: "https://nas.example.test:5001")!, username: "alice")
        try secrets.write("not json", account: account.id, item: "sign-in")
        XCTAssertThrowsError(try store.credentials(for: account)) { XCTAssertEqual($0 as? StoredSignInError, .missing) }
        secrets.readFailure = .unreadable(errSecDecode)
        XCTAssertThrowsError(try store.credentials(for: account)) {
            XCTAssertEqual($0 as? StoredSignInError, .unreadable(errSecDecode))
        }
    }

    /// A controller with one stored, current account whose repository is never opened.
    private func storedAccountController(_ secrets: MemorySecrets) throws -> (AccountController, StoredAccount) {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let store = AccountStore(defaults: defaults, secrets: secrets)
        let account = StoredAccount(serverURL: URL(string: "https://nas.example.test:5001")!, username: "alice")
        try store.save(account, password: "secret", deviceToken: nil)
        store.setCurrent(account)
        let controller = AccountController(preferences: AppPreferences(defaults: defaults), store: store,
                                           environmentFile: nil, cacheRoot: nil,
                                           makeRepository: { _, _ in throw SynologyAPIError.configuration("unused") })
        return (controller, account)
    }

    func testDeniedKeychainReadOffersRetryAndSignIn() throws {
        let secrets = MemorySecrets()
        let (controller, account) = try storedAccountController(secrets)
        secrets.readFailure = .accessDenied(errSecUserCanceled)
        controller.start()
        XCTAssertEqual(controller.phase, .signedOut)
        XCTAssertNil(controller.context)
        XCTAssertEqual(controller.storedSignInProblem, StoredSignInProblem(account: account, kind: .keychainDenied))
        XCTAssertEqual(controller.reauthenticating, account)
        XCTAssertNil(controller.notice, "The problem page explains it; the form shows nothing extra")
        let message = try XCTUnwrap(controller.storedSignInProblem?.message)
        XCTAssertEqual(message, StoredSignInError.accessDenied.message(for: account))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("restart"))
        XCTAssertEqual(controller.accounts, [account], "A denied read keeps the account")
    }

    func testRetryAfterAllowingOpensTheAccount() throws {
        let secrets = MemorySecrets()
        let (controller, account) = try storedAccountController(secrets)
        secrets.readFailure = .accessDenied(errSecAuthFailed)
        controller.start()
        controller.retryStoredSignIn()
        XCTAssertEqual(controller.storedSignInProblem?.account, account, "A second denial offers the retry again")

        secrets.readFailure = .unreadable(errSecDecode)
        controller.retryStoredSignIn()
        XCTAssertEqual(controller.storedSignInProblem?.kind, .keychainUnreadable(errSecDecode))

        secrets.readFailure = nil
        controller.retryStoredSignIn()
        XCTAssertEqual(controller.phase, .open)
        XCTAssertEqual(controller.context?.account, account)
        XCTAssertNil(controller.storedSignInProblem)
        XCTAssertNil(controller.reauthenticating)
        XCTAssertNil(controller.notice)
    }

    func testSignInAgainLeavesTheDeniedReadForTheForm() throws {
        let secrets = MemorySecrets()
        let (controller, account) = try storedAccountController(secrets)
        secrets.readFailure = .accessDenied(errSecUserCanceled)
        controller.start()
        controller.signInAgain()
        XCTAssertNil(controller.storedSignInProblem)
        XCTAssertEqual(controller.reauthenticating, account, "The form stays prefilled for the account")
        XCTAssertNil(controller.notice)
        XCTAssertEqual(controller.phase, .signedOut)
        controller.retryStoredSignIn()
        XCTAssertNil(controller.context, "Without a problem there is nothing to retry")
    }

    func testRejectedStoredSignInExplainsBeforeTheForm() async throws {
        let (controller, account) = try storedAccountController(MemorySecrets())
        controller.start()
        XCTAssertEqual(controller.phase, .open)
        await controller.requireSignIn(account, message: "The username or password was rejected.")
        XCTAssertEqual(controller.phase, .signedOut)
        XCTAssertNil(controller.context)
        XCTAssertEqual(controller.storedSignInProblem,
                       StoredSignInProblem(account: account, kind: .rejected(message: "The username or password was rejected.")))
        XCTAssertEqual(controller.storedSignInProblem?.message,
                       "The saved sign-in for \(account.displayName) didn’t work. The username or password was rejected.")
        XCTAssertEqual(controller.storedSignInProblem?.isKeychain, false)
        XCTAssertNil(controller.notice)
        XCTAssertEqual(controller.reauthenticating, account)

        controller.signInAgain()
        XCTAssertNil(controller.storedSignInProblem)
        XCTAssertNil(controller.notice, "The form does not repeat the server's message")
        XCTAssertEqual(controller.reauthenticating, account)
    }

    func testClosingAnAccountReleasesItsModel() async throws {
        let (controller, account) = try storedAccountController(MemorySecrets())
        controller.start()
        weak let model = controller.context?.model
        XCTAssertNotNil(model)
        // Lets the authentication watcher start observing.
        for _ in 0..<20 { await Task.yield() }
        await controller.requireSignIn(account, message: "rejected")
        let released = await waitUntil(timeout: .seconds(2)) { @MainActor in model == nil }
        XCTAssertTrue(released)
    }

    func testTryAgainAfterARejectionOpensTheAccount() async throws {
        let (controller, account) = try storedAccountController(MemorySecrets())
        controller.start()
        await controller.requireSignIn(account, message: "The username or password was rejected.")
        controller.retryStoredSignIn()
        XCTAssertEqual(controller.phase, .open)
        XCTAssertEqual(controller.context?.account, account)
        XCTAssertNil(controller.storedSignInProblem)
        XCTAssertNil(controller.reauthenticating)
    }

    func testMissingSecretAsksToSignInAgain() throws {
        let secrets = MemorySecrets()
        let (controller, account) = try storedAccountController(secrets)
        secrets.delete(account: account.id, item: "sign-in")
        controller.start()
        XCTAssertEqual(controller.phase, .signedOut)
        XCTAssertNil(controller.storedSignInProblem, "Nothing to retry when the sign-in is gone")
        XCTAssertEqual(controller.reauthenticating, account)
        XCTAssertEqual(controller.notice, "The saved sign-in for \(account.displayName) is missing. Sign in again.")
    }

    func testOnlyAnsweringServersAreRemembered() async {
        let unreachable = ScriptedLogin([.failure(.transport("offline"))])
        let offline = model(unreachable)
        _ = await offline.submit()
        XCTAssertNil(offline.answeringServer)

        let rejected = ScriptedLogin([.failure(.api(400))])
        let wrongPassword = model(rejected)
        _ = await wrongPassword.submit()
        XCTAssertEqual(wrongPassword.answeringServer?.absoluteString, "https://nas.example.test:5001")
    }

    func testUnreachableNASPointsToDeniedLocalNetworkAccess() async {
        let denied = model(ScriptedLogin([.failure(.transport("offline"))]), localNetwork: .denied)
        _ = await denied.submit()
        XCTAssertEqual(denied.errorMessage, SignInModel.unreachableMessage)
        XCTAssertEqual(denied.unreachableHint, .localNetworkDenied)

        for access in [LocalNetworkAccess.allowed, .noLocalNetwork, .undetermined] {
            let other = model(ScriptedLogin([.failure(.transport("offline"))]), localNetwork: access)
            _ = await other.submit()
            XCTAssertEqual(other.errorMessage, SignInModel.unreachableMessage)
            XCTAssertEqual(other.unreachableHint, .checkConnection, "\(access)")
        }
    }

    func testAnsweringNASGivesNoUnreachableHint() async {
        let rejected = model(ScriptedLogin([.failure(.transport("offline")), .failure(.api(400))]), localNetwork: .denied)
        _ = await rejected.submit()
        XCTAssertEqual(rejected.unreachableHint, .localNetworkDenied)
        _ = await rejected.submit()
        XCTAssertEqual(rejected.errorMessage, SynologyAPIError.api(400).localizedDescription)
        XCTAssertNil(rejected.unreachableHint, "A new attempt clears the previous hint")
    }

    func testServerSuggestionsAreRecentFirstWithoutDuplicates() throws {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let store = AccountStore(defaults: defaults, secrets: MemorySecrets())
        try store.save(StoredAccount(serverURL: URL(string: "https://stored.example.test:5001")!, username: "alice"),
                       password: "secret", deviceToken: nil)
        store.rememberServer(URL(string: "https://first.example.test:5001")!)
        store.rememberServer(URL(string: "https://stored.example.test:5001")!)
        store.rememberServer(URL(string: "https://first.example.test:5001")!)
        XCTAssertEqual(store.serverSuggestions, ["https://first.example.test:5001", "https://stored.example.test:5001"])
        for index in 0..<15 { store.rememberServer(URL(string: "https://nas\(index).example.test")!) }
        XCTAssertEqual(defaults.stringArray(forKey: AccountStore.recentServersKey)?.count, AccountStore.recentServerLimit)
    }

    func testSavedThumbnailDownloadSurvivesSuspension() {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let request = ThumbnailPreloadModel.Request(earliest: "2024-01-01", latest: "2024-02-01",
                                                    includesSharedSpace: true, size: "m")
        defaults.set(try? JSONEncoder().encode(request), forKey: ThumbnailPreloadModel.requestKey(namespace: "ns"))
        let model = ThumbnailPreloadModel(defaults: defaults)
        model.suspend()
        XCTAssertEqual(model.savedRequest(namespace: "ns"), request)
        XCTAssertNil(model.savedRequest(namespace: "other"))
    }

    func testPreferencesPageIsShownUntilConfirmedOnThisMac() async throws {
        let defaults = UserDefaults(suiteName: "SignInTests-\(UUID().uuidString)")!
        let controller = AccountController(
            preferences: AppPreferences(defaults: defaults),
            store: AccountStore(defaults: defaults, secrets: MemorySecrets()),
            environmentFile: nil,
            makeRepository: { _, _ in throw SynologyAPIError.configuration("unused") })
        func signedIn(_ name: String) -> SignedInAccount {
            SignedInAccount(account: StoredAccount(serverURL: URL(string: "https://nas.example:5001")!, username: name),
                            password: "pw", deviceToken: nil)
        }

        await controller.completeSignIn(signedIn("first"))
        XCTAssertEqual(controller.setupStep, .preferences)
        XCTAssertFalse(controller.skippedPreferencesSetup)

        controller.finishPreferencesSetup()
        XCTAssertEqual(controller.setupStep, .download)
        XCTAssertTrue(controller.preferences.hasConfirmedSetupPreferences)

        await controller.completeSignIn(signedIn("second"))
        XCTAssertEqual(controller.setupStep, .download)
        XCTAssertTrue(controller.skippedPreferencesSetup)
    }
}
