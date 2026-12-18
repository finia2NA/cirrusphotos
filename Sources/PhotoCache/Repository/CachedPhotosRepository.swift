import Foundation
import SynologyAPI

/// The single coordination actor for all cached Photos resources.
///
/// State values and resource extensions share this actor's isolation. In particular,
/// metadata mutation epochs and the pending overlay of local writes must stay ordered together;
/// splitting these pipelines into independent actors would weaken that guarantee.
public actor CachedPhotosRepository {
    public let store: DiskCache
    let client: any PhotosTransport
    let credentials: SynologyCredentials
    public nonisolated let namespace: String
    /// The directory holding every account's cache, when this repository uses the default
    /// location; nil for an injected cache root, which takes no part in the shared maximum.
    public nonisolated let sharedCacheRoot: URL?
    let runID = UUID().uuidString
    let gate = NetworkGate()
    let fullImageGate = FullImageGate()
    let videoTransferGate = VideoTransferGate()
    var authenticationState = RepositoryAuthenticationState()
    var metadata = MetadataEngineState()
    var imageWork = RepositoryImageWork()
    let favoriteStates: [PhotoSpace: RepositoryFavoriteState] = [.personal: .init(), .shared: .init()]
    var itemMutations = RepositoryItemMutationState()
    private nonisolated let removalIDs: PendingRemovalIDs
    var pending: RepositoryPendingOverlay
    var incomingAccess: [PhotoCollectionDescriptor: IncomingAlbum] = [:]
    var avatars: [AvatarIdentity: Data] = [:]
    var activeMutations: Set<MutationLane> = []
    var avatarTasks: [AvatarIdentity: AvatarWork] = [:]
    /// The NAS refuses a new account's uploads until its Photos settings have been read once.
    var userSettingsRead = false

    /// Items a local write is taking out of `collection`, for views that rebuild synchronously.
    public nonisolated func pendingRemovalIDs(in collection: PhotoCollectionDescriptor) -> Set<Int64> { removalIDs[collection] }

    public init(credentials: SynologyCredentials, baseURL: URL? = nil,
                budget: Int64 = CacheBudget.bytes(at: 0.5), cacheRoot: URL? = nil,
                transport: (any PhotosTransport)? = nil) throws {
        let server = baseURL ?? credentials.serverURL
        if transport == nil, server == nil {
            throw SynologyAPIError.configuration("The credentials do not name a NAS URL.")
        }
        self.credentials = credentials
        let removalIDs = PendingRemovalIDs()
        self.removalIDs = removalIDs
        pending = RepositoryPendingOverlay(removalIDs: removalIDs)
        // A repository with an injected transport and no server URL keys its cache under a placeholder host.
        let namespaceServer = server ?? URL(string: "https://nas.invalid")!
        namespace = CacheKey.namespace(server: namespaceServer, account: credentials.username)
        client = transport ?? SynologyClient(baseURL: namespaceServer, trust: credentials.serverTrust)
        let root: URL
        if let cacheRoot {
            root = cacheRoot
            sharedCacheRoot = nil
        } else {
            let shared = CacheLocation.defaultRoot()
            root = shared.appendingPathComponent(namespace, isDirectory: true)
            sharedCacheRoot = shared
        }
        store = try DiskCache(root: root, budget: budget)
        if let server { CacheInventory.writeLabel(root: root, server: server, username: credentials.username) }
    }

    public func setBudget(_ bytes: Int64) async throws {
        try await store.setBudget(bytes)
        if metadata.initialized, let state = try? await store.metadataState(personalMetadataNamespace), !state.inventoryComplete { metadata.inventoryCurrent = false }
        await publishStoredLocationProjection()
    }

    public func usage() async throws -> Int64 { try await store.usage() }

    /// Whether a bulk thumbnail download should pause because the cache is nearly full.
    public func thumbnailDownloadShouldPause() async -> Bool {
        (try? await store.downloadShouldPause()) ?? false
    }

    /// Whether the cache keeps thumbnails of `size` over every other size.
    func configuresThumbnails(at size: ThumbnailSize) async -> Bool {
        await store.configuredThumbnailSize == size
    }

    /// Cancels an unfinished sign-in that no request needs any more.
    func cancelIdleLogin() {
        guard authenticationState.waiters.isEmpty, !metadata.hasDemand, !imageWork.hasDemand else { return }
        authenticationState.cancelIfUnconnected()
    }
}
