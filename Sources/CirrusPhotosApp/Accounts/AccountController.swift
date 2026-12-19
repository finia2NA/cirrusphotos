import Foundation
import Observation
import PhotoCache
import SynologyAPI

/// Everything that belongs to one signed-in account. Switching accounts replaces the
/// whole context, so no view or model keeps the previous account's state.
@MainActor
final class AccountContext: Identifiable {
    let id = UUID()
    /// Nil for `.env` credentials, which are not stored in the app.
    let account: StoredAccount?
    let title: String
    let model: LibraryModel
    let navigation: NavigationModel
    let albumPresentation = AlbumPresentationStore()
    let infoPanel = InfoPanelModel()
    let libraryFilter = LibraryFilterModel()
    let timelineSectionLoad = TimelineSectionLoadModel()
    let metadataSync = MetadataSyncModel()
    let thumbnailPreload = ThumbnailPreloadModel()
    /// The NAS host, for certificate prompts.
    let host: String

    init(account: StoredAccount?, title: String, host: String, namespace: String, session: AppSession) {
        self.account = account
        self.title = title
        self.host = host
        navigation = NavigationModel(key: NavigationModel.defaultsKey(namespace: namespace))
        model = LibraryModel(session: session)
        let signposts = ModelChangeSignposts.shared
        signposts.observe(albumPresentation, name: "AlbumPresentationStore")
        signposts.observe(navigation, name: "NavigationModel")
        signposts.observe(infoPanel, name: "InfoPanelModel")
        signposts.observe(libraryFilter, name: "LibraryFilterModel")
        signposts.observe(timelineSectionLoad, name: "TimelineSectionLoadModel")
        signposts.observe(metadataSync, name: "MetadataSyncModel")
    }

    /// Stops the account's work and ends its DSM session.
    func end() async {
        let repository = model.repository
        metadataSync.end()
        thumbnailPreload.suspend()
        timelineSectionLoad.cancel()
        infoPanel.clearBrowserContext()
        // Ends the session first, so a view update meanwhile cannot start another filter controller.
        model.end()
        await libraryFilter.end()
        await repository?.shutdown()
    }
}

/// A certificate decision for the open account.
struct CertificatePrompt: Identifiable, Equatable {
    let id = UUID()
    let contextID: UUID
    let host: String
    let fingerprint: String
}

/// Why a saved account did not open. The sign-in window explains it and offers to try
/// the saved sign-in again or to sign in again.
struct StoredSignInProblem: Equatable {
    enum Kind: Equatable {
        /// The Keychain did not hand out the sign-in; trying again asks macOS again.
        case keychainDenied
        case keychainUnreadable(OSStatus)
        /// The NAS rejected the saved sign-in, with its explanation.
        case rejected(message: String)
    }

    let account: StoredAccount
    let kind: Kind

    var isKeychain: Bool { if case .rejected = kind { false } else { true } }

    var message: String {
        switch kind {
        case .keychainDenied: StoredSignInError.accessDenied.message(for: account)
        case .keychainUnreadable(let status): StoredSignInError.unreadable(status).message(for: account)
        case .rejected(let message): "The saved sign-in for \(account.displayName) didn’t work. \(message)"
        }
    }
}

/// Owns the active account. A `.env` file beside the project wins, which keeps
/// development and `make switch-user` working; otherwise accounts come from the
/// sign-in window and are kept in `AccountStore`.
@MainActor
@Observable
final class AccountController {
    enum Phase: Equatable {
        /// No account is open; the window shows sign-in.
        case signedOut
        case open
        /// Opening or closing an account.
        case switching
    }

    let preferences: AppPreferences
    @ObservationIgnored let store: AccountStore
    private(set) var context: AccountContext?
    private(set) var phase: Phase = .signedOut
    /// A message for the sign-in window, such as why the previous account was closed.
    private(set) var notice: String?
    /// The account whose saved sign-in did not open; the sign-in form is prefilled for it.
    private(set) var reauthenticating: StoredAccount?
    /// Why the saved account did not open; the sign-in window explains it before the form.
    private(set) var storedSignInProblem: StoredSignInProblem?
    /// After a new sign-in the sign-in window continues with setup before the library shows.
    enum SetupStep: Equatable {
        /// Thumbnail quality and cache size.
        case preferences
        /// What to download ahead for offline use.
        case download
    }

    /// The setup page shown after a new sign-in; nil once the library is shown.
    var setupStep: SetupStep?
    /// The preferences page was skipped for this sign-in because it was completed before.
    private(set) var skippedPreferencesSetup = false
    /// The open account's NAS presented a certificate macOS cannot verify.
    var certificatePrompt: CertificatePrompt?
    let usesEnvironmentFile: Bool
    private let cacheRoot: URL?
    @ObservationIgnored private let makeRepository: @MainActor (SynologyCredentials, AppPreferences) throws -> CachedPhotosRepository
    @ObservationIgnored private var statusTask: Task<Void, Never>?

    init(preferences: AppPreferences, store: AccountStore = AccountStore(),
         environmentFile: URL? = CredentialStore.environmentFile(),
         cacheRoot: URL? = CacheLocation.defaultRoot(),
         makeRepository: @escaping @MainActor (SynologyCredentials, AppPreferences) throws -> CachedPhotosRepository = AccountController.liveRepository) {
        self.preferences = preferences
        self.store = store
        self.usesEnvironmentFile = environmentFile != nil
        self.cacheRoot = cacheRoot
        self.makeRepository = makeRepository
    }

    static func liveRepository(_ credentials: SynologyCredentials, _ preferences: AppPreferences) throws -> CachedPhotosRepository {
        try CachedPhotosRepository(credentials: credentials, budget: preferences.budgetBytes)
    }

    var accounts: [StoredAccount] { usesEnvironmentFile ? [] : store.accounts }

    /// Opens the `.env` account or the last used stored account.
    func start() {
        guard context == nil, phase != .switching else { return }
        if usesEnvironmentFile {
            open(account: nil, title: "Development account (.env)") { [store] in
                let loaded = try CredentialStore.load()
                guard let host = loaded.serverURL?.host, let pin = store.environmentPin(host: host) else { return loaded }
                return SynologyCredentials(username: loaded.username, password: loaded.password,
                                           secondFactor: loaded.secondFactor, serverURL: loaded.serverURL,
                                           serverTrust: .pinned(sha256: pin))
            }
        } else {
            removeOrphanedCaches()
            if let account = store.currentAccount { openStored(account) }
        }
    }

    /// Deletes caches of accounts that are no longer signed in. Skipped for the `.env`
    /// account, which has no stored sign-in.
    private func removeOrphanedCaches() {
        guard let root = cacheRoot else { return }
        let kept = Set(store.accounts.map(Self.namespace(of:)))
        Task.detached(priority: .utility) { CacheInventory.removeAll(except: kept, root: root) }
    }

    /// Stores a verified sign-in and opens it, replacing any open account. Only an account that
    /// was not stored yet continues with setup, whose Back forgets it again. Throws when the
    /// sign-in could not be stored, which changes nothing.
    func completeSignIn(_ signedIn: SignedInAccount) async throws {
        let isNew = !store.accounts.contains { $0.id == signedIn.account.id }
        try store.save(signedIn.account, password: signedIn.password, deviceToken: signedIn.deviceToken)
        await close()
        if isNew {
            skippedPreferencesSetup = preferences.hasConfirmedSetupPreferences
            setupStep = skippedPreferencesSetup ? .download : .preferences
        }
        openStored(signedIn.account)
    }

    /// Records the thumbnail and cache size choice and continues to the download page.
    func finishPreferencesSetup() {
        preferences.hasConfirmedSetupPreferences = true
        setupStep = .download
    }

    func switchTo(_ account: StoredAccount) async {
        guard account.id != context?.account?.id else { return }
        await close()
        openStored(account)
    }

    /// Signs out of a stored account: forgets its password and trusted device and deletes
    /// its cache. An open account is closed first, then another saved account opens, or
    /// the sign-in window when none is left.
    func signOut(_ account: StoredAccount) async {
        let wasOpen = context?.account?.id == account.id
        if wasOpen { await close() }
        forget(account)
        if storedSignInProblem?.account.id == account.id { storedSignInProblem = nil }
        if reauthenticating?.id == account.id { reauthenticating = nil }
        notice = nil
        if wasOpen, let next = store.accounts.first { openStored(next) }
        else if let model = context?.model { await model.applySharedBudget() }
    }

    /// Leaves setup for the sign-in form: forgets the just-added sign-in and its empty cache.
    /// Does nothing outside setup, where the open account may hold cached photos.
    func backToSignIn() async {
        guard setupStep != nil, let account = context?.account else { return }
        await close()
        forget(account)
    }

    /// Deletes everything kept for a closed account: its sign-in, saved state and cache.
    private func forget(_ account: StoredAccount) {
        let namespace = Self.namespace(of: account)
        store.remove(account)
        UserDefaults.standard.removeObject(forKey: ThumbnailPreloadModel.requestKey(namespace: namespace))
        UserDefaults.standard.removeObject(forKey: NavigationModel.defaultsKey(namespace: namespace))
        UploadFolderStore.forget(namespace: namespace)
        if let cacheRoot { try? CacheInventory.remove(namespace: namespace, root: cacheRoot) }
    }

    static func namespace(of account: StoredAccount) -> String {
        CacheKey.namespace(server: account.serverURL, account: account.username)
    }

    /// Reads the account's sign-in, then opens it. A missing one goes to the sign-in form;
    /// one the Keychain did not hand out becomes a `storedSignInProblem`.
    private func openStored(_ account: StoredAccount) {
        store.setCurrent(account)
        storedSignInProblem = nil
        reauthenticating = nil
        let credentials: SynologyCredentials
        do throws(StoredSignInError) {
            credentials = try store.credentials(for: account)
        } catch {
            setupStep = nil
            phase = .signedOut
            reauthenticating = account
            switch error {
            case .missing:
                notice = error.message(for: account)
            case .accessDenied:
                notice = nil
                storedSignInProblem = StoredSignInProblem(account: account, kind: .keychainDenied)
            case .unreadable(let status):
                notice = nil
                storedSignInProblem = StoredSignInProblem(account: account, kind: .keychainUnreadable(status))
            }
            return
        }
        open(account: account, title: account.displayName) { credentials }
    }

    /// Leaves the problem for the sign-in form, prefilled for that account.
    func signInAgain() {
        guard storedSignInProblem != nil else { return }
        storedSignInProblem = nil
        notice = nil
    }

    /// Opens the account with its saved sign-in again: the Keychain is read again, which
    /// asks macOS again, and the NAS is asked again.
    func retryStoredSignIn() {
        guard let account = storedSignInProblem?.account, context == nil, phase == .signedOut else { return }
        openStored(account)
    }

    private func open(account: StoredAccount?, title: String, host: String? = nil,
                      credentials: @escaping @MainActor () throws -> SynologyCredentials) {
        let preferences = preferences
        let makeRepository = makeRepository
        let session = AppSession(preferences: preferences) { preferences in
            try makeRepository(try credentials(), preferences)
        }
        let environment = account == nil ? try? CredentialStore.load() : nil
        let host = host ?? account?.host ?? environment?.serverURL?.host ?? "the NAS"
        let namespace = account.map(Self.namespace(of:))
            ?? environment.flatMap { loaded in loaded.serverURL.map { CacheKey.namespace(server: $0, account: loaded.username) } }
            ?? "unavailable"
        let context = AccountContext(account: account, title: title, host: host, namespace: namespace, session: session)
        self.context = context
        phase = .open
        notice = nil
        watchAuthentication(context)
    }

    private func close() async {
        certificatePrompt = nil
        setupStep = nil
        skippedPreferencesSetup = false
        statusTask?.cancel()
        statusTask = nil
        guard let context else { phase = .signedOut; return }
        phase = .switching
        self.context = nil
        await context.end()
        DecodedImages.shared.clear()
        phase = .signedOut
    }

    /// Trusts the certificate the open account's NAS presented and reconnects with it pinned.
    func trustPresentedCertificate() async {
        guard let prompt = certificatePrompt, let context, context.id == prompt.contextID else { return }
        certificatePrompt = nil
        let account = context.account
        await close()
        if let account {
            openStored(store.pin(prompt.fingerprint, for: account))
        } else {
            store.setEnvironmentPin(prompt.fingerprint, host: prompt.host)
            start()
        }
    }

    /// Asks about an untrusted certificate for any account. When the NAS rejects a stored
    /// account's sign-in, close it and ask again; `.env` accounts keep their status display,
    /// since their fix is editing `.env`.
    private func watchAuthentication(_ context: AccountContext) {
        let account = context.account
        let host = context.host
        let contextID = context.id
        statusTask = Task { [weak self, weak model = context.model] in
            // A stream ends its wait when the task is canceled, and nothing here keeps the model alive.
            let (changes, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            var iterator = changes.makeAsyncIterator()
            while !Task.isCancelled {
                withObservationTracking { _ = model?.authenticationStatus } onChange: { changed.yield() }
                guard await iterator.next(isolation: #isolation) != nil, !Task.isCancelled,
                      let status = model?.authenticationStatus else { return }
                switch status {
                case .untrustedCertificate(let fingerprint):
                    self?.certificatePrompt = CertificatePrompt(contextID: contextID, host: host, fingerprint: fingerprint)
                case .needsSignIn(let message):
                    if let account { await self?.requireSignIn(account, message: message); return }
                default:
                    break
                }
            }
        }
    }

    /// Closes a stored account whose sign-in the NAS rejected and explains why.
    /// Internal for tests.
    func requireSignIn(_ account: StoredAccount, message: String) async {
        guard context?.account?.id == account.id else { return }
        await close()
        reauthenticating = account
        notice = nil
        storedSignInProblem = StoredSignInProblem(account: account, kind: .rejected(message: message))
    }
}
