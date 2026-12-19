import Combine
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

struct TimelineWarmingTarget {
    let collection: PhotoCollectionDescriptor
    let snapshot: TimelineSnapshot
    let revision: Int
    let title: String
}

struct TimelineWarmingTargetDiscovery {
    let targets: [TimelineWarmingTarget]
    let failures: [String]
}

@MainActor
@Observable
final class LibraryModel {
    enum TimelineUpdateReason: Equatable {
        case authoritativeLoad
        case favoriteMutationRefresh
    }

    @ObservationIgnored var selectionAuthorities: [PhotoCollectionDescriptor: PhotoSelectionAuthority] = [:]
    @ObservationIgnored var sessionSources: [PhotoCollectionDescriptor: PhotoCollectionDescriptor] = [:]
    /// What a view that only stacks shows, by its collection. A view with filter criteria has no entry.
    @ObservationIgnored private var stackedSources: [PhotoCollectionDescriptor: PhotoCollectionDescriptor] = [:]
    var albumOperation: AlbumOperation?
    var itemDeletion: ItemDeletion?
    @ObservationIgnored var itemDeletionTask: Task<Void, Never>?
    @ObservationIgnored var albumOperationTask: Task<Void, Never>?
    @ObservationIgnored var filterAuthorities: [PhotoCollectionDescriptor: [[Bool]]] = [:]
    /// Folders already recorded in History this session for details that could not be read.
    @ObservationIgnored var reportedUnreadableFolders: Set<PhotoCollectionDescriptor> = []
    @ObservationIgnored var filterMemberships: [PhotoCollectionDescriptor: [[Int64]]] = [:]
    /// Hidden stack files by shown item ID, for stacked filter collections.
    @ObservationIgnored var stackMembers: [PhotoCollectionDescriptor: [Int64: [Int64]]] = [:]
    /// Stack favorites and file types by shown item ID, for stacked filter collections.
    @ObservationIgnored var stackSummaries: [PhotoCollectionDescriptor: [Int64: PhotoStackSummary]] = [:]
    // Per-collection timeline state. Untracked storage: every write bumps the tracked
    // `collectionStateRevision` through `collectionStateChanged()`, immediately, or coalesced
    // while background warming delivers timelines that no view displays yet. Readers go
    // through the accessors below, which register the revision as their dependency.
    @ObservationIgnored private(set) var snapshots: [PhotoCollectionDescriptor: TimelineSnapshot] = [:] { didSet { collectionStateChanged() } }
    @ObservationIgnored private(set) var snapshotRevisions: [PhotoCollectionDescriptor: Int] = [:] { didSet { collectionStateChanged() } }
    @ObservationIgnored private(set) var viewerSnapshotRevisions: [PhotoCollectionDescriptor: Int] = [:] { didSet { collectionStateChanged() } }
    @ObservationIgnored private(set) var timelineVerifications: [PhotoCollectionDescriptor: Bool] = [:] { didSet { collectionStateChanged() } }
    @ObservationIgnored private(set) var collectionErrors: [PhotoCollectionDescriptor: String] = [:] { didSet { collectionStateChanged(); noteConnectionState() } }
    /// Shared Library and Favorites timelines the NAS refused with API error 801: the Library
    /// for folder-only access, both for accounts without Shared Space permission.
    @ObservationIgnored private var timelineDenials: Set<PhotoCollectionDescriptor> = [] { didSet { collectionStateChanged() } }
    /// The NAS reports no Shared Space permission for this account. Asked once a Shared timeline is refused.
    @ObservationIgnored private var sharedSpaceAccessDenied = false { didSet { collectionStateChanged() } }
    @ObservationIgnored private(set) var sharedSpaceAccessTask: Task<Void, Never>?
    /// Refresh and reload ask again at the next refused Shared timeline.
    @ObservationIgnored private var sharedSpaceAccessStale = false
    private(set) var collectionStateRevision: UInt64 = 0
    @ObservationIgnored private var quietCollectionUpdates = false
    @ObservationIgnored private var pendingCollectionAnnouncement: Task<Void, Never>?
    private static let quietAnnouncementDelay: Duration = .seconds(1)
    private(set) var isLoading = true
    private(set) var authenticationStatus: AuthenticationStatus = .notStarted { didSet { noteConnectionState() } }
    /// False while signed-in requests find the NAS unreachable.
    private(set) var nasReachable = true { didSet { if nasReachable != oldValue { noteConnectionState() } } }
    private(set) var retryRevision = 0
    private(set) var canToggleViewerFavorite = false
    private(set) var canCloseViewer = false
    private(set) var canNavigateBack = false
    private(set) var canOpenSelectedPhoto = false
    private(set) var browserCommandsActive = false
    /// Observed mirror of a non-empty `browserCommandSnapshot` selection, so toolbar
    /// controls that read the (unobserved) snapshot re-render when the selection empties.
    private(set) var browserHasSelection = false
    /// Whether the browser selection-favorite action may begin (selection non-empty, no confirmation pending).
    private(set) var canToggleBrowserFavorite = false
    /// How many files of a small browser selection, stack files included, are favorites.
    var browserSelectionFavorite = FavoriteMark.none
    @ObservationIgnored var favoriteStateKey: String?
    @ObservationIgnored var favoriteStateTask: Task<Void, Never>?
    @ObservationIgnored var favoriteObserverTasks: [Task<Void, Never>] = []
    @ObservationIgnored var favoriteObserverRepository: ObjectIdentifier?
    /// Pending confirmation for a large selection-favorite action; nil when no confirmation is needed.
    var pendingFavoriteConfirmation: SelectionFavoriteConfirmation?
    var rotationBusy = false
    var thumbnailRotationProgress: ThumbnailRotationProgress?
    var isFixingThumbnailRotations = false
    private(set) var metadataInvalidationRevision: UInt64 = 0
    private(set) var cacheResetInProgress = false
    private(set) var cacheResetError: String?
    private(set) var folderRefreshRevision: UInt64 = 0
    /// Advances when the People, Subjects, Tags and Places lists should reload in place.
    private(set) var collectionIndexRevision: UInt64 = 0
    private(set) var isRefreshing = false
    private(set) var refreshFailure: String? { didSet { noteConnectionState() } }
    /// The last state `noteConnectionState` saw, and whether a lost-connection notice is showing.
    @ObservationIgnored var lastConnectionState: ConnectionState?
    @ObservationIgnored var connectionLossNoticed = false
    /// Whether the NAS has been reached this session. Until then, failing to reach it is
    /// expected (offline launch) and posts no notice.
    @ObservationIgnored var hasConnected = false
    var albumMembershipRevision: UInt64 = 0
    @ObservationIgnored var changedAlbumID: Int64?
    private(set) var mapFilterInvalidationRevision: UInt64 = 0
    @ObservationIgnored private(set) var invalidatedMapFilter: PhotoCollectionDescriptor?
    @ObservationIgnored var browserSelectionStates: [PhotoCollectionDescriptor: BrowserSelectionState] = [:]
    @ObservationIgnored var browserCommandHandler: ((BrowserSelectionCommand) -> Void)?
    @ObservationIgnored var browserCommandOwner: UUID?
    @ObservationIgnored var browserCommandSnapshot: BrowserCommandSnapshot = .inactive
    /// Observed mirror of the active `browserCommandSnapshot`'s collection, so menu commands are
    /// enabled again when the browser of a replaced collection publishes its selection.
    private(set) var browserCommandCollection: PhotoCollectionDescriptor = .library(.personal)
    /// Changes when the browser command selection's collection, timeline or ordinals change,
    /// for views that follow the selection without observing every snapshot.
    private(set) var browserSelectionRevision: UInt64 = 0
    /// The collection the shown browser displays, set by the shell; nil while none is shown.
    var displayedBrowserCollection: PhotoCollectionDescriptor? {
        didSet {
            guard displayedBrowserCollection != oldValue else { return }
            passiveBrowserSnapshots = passiveBrowserSnapshots.filter { $0.key == displayedBrowserCollection }
            browserSelectionRevision &+= 1
        }
    }
    /// The name of the folder the shown browser displays, set by the shell; nil outside folder view.
    var displayedFolderName: String?
    /// The latest snapshot of each shown browser, focused or not, so the sidebar album
    /// shortcuts still act on its selection while the sidebar has focus.
    /// Running and just-finished album additions, observed only by the sidebar rows.
    @ObservationIgnored let albumAdditions = AlbumAdditionStatusStore()
    @ObservationIgnored var passiveBrowserSnapshots: [PhotoCollectionDescriptor: BrowserCommandSnapshot] = [:]
    /// The viewer photo as a one-item album selection, recomputed when the photo changes.
    @ObservationIgnored var viewerShortcutSnapshot: BrowserCommandSnapshot?
    @ObservationIgnored var viewerShortcutKey: ViewerShortcutKey?
    private(set) var viewerShortcutRevision: UInt64 = 0
    /// The last snapshot published while the browser was the key responder. Kept after the
    /// Info panel takes key so its rating control can still act on the selection.
    @ObservationIgnored var lastActiveBrowserSnapshot: BrowserCommandSnapshot?
    @ObservationIgnored weak var activeViewer: PhotoViewerPresentation?
    @ObservationIgnored var viewerCloseHandler: (() -> Void)?
    @ObservationIgnored var backHandler: (() -> Void)?
    /// Installed by the main window; opens a place in the Places destination.
    @ObservationIgnored var openPlaceHandler: ((Int64, PhotoSpace) -> Void)?
    @ObservationIgnored var thumbnailRotationTask: Task<Void, Never>?
    /// Browser and Info panel favorite changes run one after another.
    @ObservationIgnored var favoriteWriteTail: Task<Void, Never>?
    /// Rating and tag edits run one after another.
    @ObservationIgnored var annotationWriteTail: Task<Void, Never>?
    /// Rating and tag edits that wait or run.
    @ObservationIgnored var pendingAnnotationEdits = 0
    /// Resumes the queued favorite change waiting for the confirmation alert.
    @ObservationIgnored var favoriteConfirmationReply: CheckedContinuation<Bool, Never>?
    var authenticationFailed: Bool {
        switch authenticationStatus {
        case .failed, .unreachable, .needsSignIn, .untrustedCertificate: true
        case .notStarted, .loggingIn, .signedIn: false
        }
    }
    private(set) var cacheUsage: Int64 = 0
    /// Advances when the shared maximum was applied, which can shrink other accounts' caches.
    private(set) var cacheInventoryRevision = 0
    private(set) var albums: [AlbumSummary] = []
    private(set) var albumsVerified = false
    /// Why each album list could not be read; a list's error ends when that list is read again.
    private var ownedAlbumsError: String?
    private var incomingAlbumsError: String?
    var albumListError: String? { ownedAlbumsError ?? incomingAlbumsError }
    private(set) var presentationNamespace: String?
    let session: AppSession
    /// The session's Activity panel, where tracked changes report progress and failures.
    var activity: ActivityCenter { session.activity }
    /// Album writes run one at a time; the repository rejects concurrent album mutations.
    @ObservationIgnored var albumWriteTail: Task<Void, Never>?
    /// Tracked so observers that check it (warming, command availability) re-run once
    /// `load()` opens the repository.
    private(set) var repository: CachedPhotosRepository?
    @ObservationIgnored var started = false
    @ObservationIgnored var authenticationTask: Task<Void, Never>?
    @ObservationIgnored var reachabilityTask: Task<Void, Never>?
    @ObservationIgnored var refreshTasks: [PhotoCollectionDescriptor: Task<Void, Never>] = [:]
    @ObservationIgnored var albumsTask: Task<Void, Never>?
    @ObservationIgnored var incomingAlbumsTask: Task<Void, Never>?
    @ObservationIgnored var ownedAlbums: [AlbumSummary] = []
    @ObservationIgnored var receivedIncomingAlbums: [AlbumSummary] = []
    @ObservationIgnored var ownedAlbumsVerified = false
    @ObservationIgnored var incomingAlbumsVerified = false
    @ObservationIgnored var metadataResetTask: Task<Void, Never>?
    @ObservationIgnored var albumSharingObservationTask: Task<Void, Never>?
    @ObservationIgnored var mapFilterInvalidationTask: Task<Void, Never>?
    @ObservationIgnored var albumListRequested = false
    @ObservationIgnored var openedCollections: Set<PhotoCollectionDescriptor> = []
    @ObservationIgnored var collectionFetchTasks: [PhotoCollectionDescriptor: Task<Void, Never>] = [:]

    var preferences: AppPreferences { session.preferences }
    @ObservationIgnored var preferenceObservations: Set<AnyCancellable> = []
    @ObservationIgnored var thumbnailPolicyRevision: UInt64 = 0
    @ObservationIgnored var sharedBudgetRevision: UInt64 = 0

    convenience init(repository: CachedPhotosRepository? = nil, preferences: AppPreferences = AppPreferences(),
                     activity: ActivityCenter = ActivityCenter()) {
        self.init(session: AppSession(preferences: preferences, repository: repository, activity: activity))
    }

    init(session: AppSession) {
        self.session = session
        self.repository = session.repository
        self.presentationNamespace = session.repository?.namespace
        let preferences = session.preferences
        // The repository applies the thumbnail and budget preferences; latest change wins.
        preferences.$thumbnailSize.dropFirst().removeDuplicates().sink { [weak self] size in
            guard let self, let repository = self.repository else { return }
            self.thumbnailPolicyRevision &+= 1
            let revision = self.thumbnailPolicyRevision
            Task { [weak self] in
                guard self?.thumbnailPolicyRevision == revision else { return }
                try? await repository.setConfiguredThumbnailSize(size)
            }
        }.store(in: &preferenceObservations)
        // Slider drags settle before closed accounts are trimmed or the open cache evicts.
        preferences.$budgetFraction.dropFirst().removeDuplicates()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.applySharedBudget() }
            }.store(in: &preferenceObservations)
    }


    private func collectionStateChanged() {
        guard quietCollectionUpdates else {
            pendingCollectionAnnouncement?.cancel()
            pendingCollectionAnnouncement = nil
            collectionStateRevision &+= 1
            return
        }
        guard pendingCollectionAnnouncement == nil else { return }
        pendingCollectionAnnouncement = Task { [weak self] in
            try? await Task.sleep(for: Self.quietAnnouncementDelay)
            guard let self, !Task.isCancelled else { return }
            self.pendingCollectionAnnouncement = nil
            self.collectionStateRevision &+= 1
        }
    }

    func snapshot(for collection: PhotoCollectionDescriptor) -> TimelineSnapshot? {
        _ = collectionStateRevision
        return snapshots[collection]
    }
    /// The collection itself, or the source of a view that only stacks, which hides no photos.
    func unstackedCollection(for collection: PhotoCollectionDescriptor) -> PhotoCollectionDescriptor {
        _ = collectionStateRevision
        return stackedSources[collection] ?? collection
    }
    func snapshotRevision(for collection: PhotoCollectionDescriptor) -> Int {
        _ = collectionStateRevision
        return snapshotRevisions[collection, default: 0]
    }
    func viewerSnapshotRevision(for collection: PhotoCollectionDescriptor) -> Int {
        _ = collectionStateRevision
        return viewerSnapshotRevisions[collection, default: 0]
    }
    func timelineVerified(for collection: PhotoCollectionDescriptor) -> Bool {
        _ = collectionStateRevision
        return timelineVerifications[collection] == true
    }
    func error(for collection: PhotoCollectionDescriptor) -> String? {
        _ = collectionStateRevision
        return collectionErrors[collection]
    }
    /// Whether the NAS refused the collection's timeline with API error 801.
    func timelineDenied(for collection: PhotoCollectionDescriptor) -> Bool {
        _ = collectionStateRevision
        return timelineDenials.contains(collection)
    }
    /// Whether the NAS reports that this account may not use Shared Space at all.
    var sharedSpaceUnavailable: Bool {
        _ = collectionStateRevision
        return sharedSpaceAccessDenied
    }

    func albumName(for collection: PhotoCollectionDescriptor) -> String? {
        album(for: collection)?.name
    }

    func album(for collection: PhotoCollectionDescriptor) -> AlbumSummary? {
        let source = sessionSources[collection] ?? collection
        return albums.first { $0.collection == source }
    }

    /// Starts loading the Personal Space album list on first demand.
    func ensureAlbumsLoaded() {
        albumListRequested = true
        startAlbumListFetchIfNeeded()
    }

    func startAlbumListFetchIfNeeded() {
        guard let repository else { return }
        if albumsTask == nil {
            albumsTask = Task { [weak self] in
                for await event in await repository.albums() {
                    guard !Task.isCancelled else { return }
                    self?.receiveAlbums(event, incoming: false)
                }
            }
        }
        if incomingAlbumsTask == nil {
            incomingAlbumsTask = Task { [weak self] in
                for await event in await repository.incomingAlbums() {
                    guard !Task.isCancelled else { return }
                    self?.receiveAlbums(event, incoming: true)
                }
            }
        }
    }

    /// Starts loading a persistent collection lazily. Session-derived collections
    /// own their snapshots and are registered separately.
    /// `quiet` coalesces the resulting change announcements; background warming uses it.
    func ensureCollectionLoaded(_ collection: PhotoCollectionDescriptor, quiet: Bool = false) {
        guard !collection.isSessionDerived else { return }
        openedCollections.insert(collection)
        startCollectionFetchIfNeeded(collection, quiet: quiet)
    }

    /// Album and folder timelines read at once during warming discovery.
    static let warmingDiscoveryConcurrency = 5

    enum TimelineWarmingDiscoveryEvent {
        /// More collections are known to need resolving.
        case listed(Int)
        /// One collection was resolved; nil when its timeline could not be loaded.
        case resolved(TimelineWarmingTarget?)
    }

    /// Resolves every persistent collection that participates in explicit metadata
    /// warming: the library targets, then the owned albums a few at a time. `report`
    /// receives each target as soon as its timeline is verified. A timeline the NAS
    /// refuses (`timelineDenied`) is settled: it is skipped, not reported as a failure.
    func discoverTimelineWarmingTargets(includeSharedSpace: Bool = false,
                                        report: (TimelineWarmingDiscoveryEvent) -> Void = { _ in }) async -> TimelineWarmingTargetDiscovery {
        guard repository != nil else {
            return .init(targets: [], failures: ["The photo repository is unavailable."])
        }
        var targets: [TimelineWarmingTarget] = []
        var failures: [String] = []
        func resolve(_ collection: PhotoCollectionDescriptor) {
            guard !Task.isCancelled, let title = warmingTitle(for: collection) else { return }
            if timelineVerified(for: collection), let snapshot = snapshot(for: collection) {
                let target = TimelineWarmingTarget(collection: collection, snapshot: snapshot,
                                                   revision: snapshotRevision(for: collection), title: title)
                targets.append(target)
                report(.resolved(target))
            } else if timelineDenied(for: collection) {
                report(.resolved(nil))
            } else {
                failures.append("\(title): \(error(for: collection) ?? "timeline could not be loaded")")
                report(.resolved(nil))
            }
        }

        let baseCollections: [PhotoCollectionDescriptor] = [.library(.personal), .favorites(.personal)] + (includeSharedSpace ? [.library(.shared), .favorites(.shared)] : [])
        report(.listed(baseCollections.count))
        for collection in baseCollections {
            startCollectionFetchIfNeeded(collection)
        }
        for collection in baseCollections {
            await collectionFetchTasks[collection]?.value
            resolve(collection)
        }

        ensureAlbumsLoaded()
        await albumsTask?.value
        if !ownedAlbumsVerified {
            failures.append("Albums: \(albumListError ?? "album list could not be loaded")")
        }
        let albumCollections = ownedAlbums.compactMap(\.collection)
        report(.listed(albumCollections.count))
        await withTaskGroup(of: PhotoCollectionDescriptor.self) { group in
            for (offset, collection) in albumCollections.enumerated() {
                if offset >= Self.warmingDiscoveryConcurrency, let finished = await group.next() { resolve(finished) }
                guard !Task.isCancelled else { break }
                ensureCollectionLoaded(collection, quiet: true)
                let task = collectionFetchTasks[collection]
                group.addTask { await task?.value; return collection }
            }
            for await finished in group { resolve(finished) }
        }
        return .init(targets: targets, failures: failures)
    }

    private func warmingTitle(for collection: PhotoCollectionDescriptor) -> String? {
        switch collection {
        case .library(.personal): "Personal Library"
        case .library(.shared): "Shared Library"
        case .favorites(.personal): "Favorites"
        case .favorites(.shared): "Shared Favorites"
        case .album(let id): albumName(for: collection) ?? "Album \(id)"
        case .folder, .person, .subject, .tag, .place, .recentlyAdded, .incomingAlbum, .mapFilter, .libraryFilter: nil
        }
    }

    // MARK: - Session Collections

    /// Publishes a session-only collection snapshot (a map filter) without fetching.
    func filterAuthority(for collection: PhotoCollectionDescriptor) -> [[Bool]]? { filterAuthorities[collection] }

    func filterMembership(for collection: PhotoCollectionDescriptor) -> [[Int64]]? { filterMemberships[collection] }
    /// The number of files in each stack of a stacked view, by the item ID shown for it.
    func stackMembers(for collection: PhotoCollectionDescriptor) -> [Int64: [Int64]] { stackMembers[collection] ?? [:] }
    func stackSummaries(for collection: PhotoCollectionDescriptor) -> [Int64: PhotoStackSummary] {
        stackSummaries[collection] ?? [:]
    }
    func stackFiles(for collection: PhotoCollectionDescriptor) -> StackFiles {
        StackFiles(members: stackMembers(for: collection), summaries: stackSummaries(for: collection))
    }
    /// The files a selection stands for, counting every file of a selected stack.
    func fileCount(of selection: PhotoSelectionSnapshot) -> Int {
        fileCount(of: selection.selectedOrdinals, in: selection.collection)
    }
    private func fileCount(of ordinals: IndexSet, in collection: PhotoCollectionDescriptor) -> Int {
        stackFiles(for: collection).count(selected: ordinals, membership: filterMembership(for: collection))
    }
    /// How many files of the item and, in a stacked view, of its stack are favorites.
    /// Observing views update when a re-registration changes the stack's count.
    func favoriteMark(_ item: PhotoItem, in collection: PhotoCollectionDescriptor) -> FavoriteMark {
        _ = collectionStateRevision
        let hidden = stackMembers(for: collection)[item.id]?.count ?? 0
        let favorites = (stackSummaries(for: collection)[item.id]?.favoriteMembers ?? 0) + (item.isFavorite ? 1 : 0)
        return FavoriteMark(favorites: favorites, files: hidden + 1)
    }

    func selectionAuthority(for collection: PhotoCollectionDescriptor) -> PhotoSelectionAuthority? { selectionAuthorities[collection] }
    func capabilities(for collection: PhotoCollectionDescriptor) -> CollectionCapabilities {
        let source = sessionSources[collection] ?? collection
        return CollectionCapabilities(source: source, incomingAlbums: receivedIncomingAlbums,
                                      incomingAlbumsVerified: incomingAlbumsVerified)
    }

    func registerSessionCollection(_ collection: PhotoCollectionDescriptor, snapshot: TimelineSnapshot,
                                   authority: PhotoSelectionAuthority? = nil, source: PhotoCollectionDescriptor? = nil,
                                   filterMembership: [[Int64]]? = nil, filterAuthority: [[Bool]]? = nil,
                                   stackMembers: [Int64: [Int64]] = [:], stackSummaries: [Int64: PhotoStackSummary] = [:],
                                   onlyStacks: Bool = false) {
        selectionAuthorities[collection] = authority
        stackedSources[collection] = onlyStacks ? source : nil
        self.stackMembers[collection] = stackMembers.isEmpty ? nil : stackMembers
        self.stackSummaries[collection] = stackSummaries.isEmpty ? nil : stackSummaries
        sessionSources[collection] = source.map { sessionSources[$0] ?? $0 }
        filterAuthorities[collection] = filterAuthority
        filterMemberships[collection] = filterMembership
        snapshots[collection] = snapshot
        snapshotRevisions[collection, default: 0] += 1
        timelineVerifications[collection] = true
    }

    /// Removes a session-only collection after the repository state is unregistered.
    func unregisterSessionCollection(_ collection: PhotoCollectionDescriptor) {
        snapshots.removeValue(forKey: collection)
        selectionAuthorities.removeValue(forKey: collection)
        sessionSources.removeValue(forKey: collection)
        stackedSources.removeValue(forKey: collection)
        filterAuthorities.removeValue(forKey: collection)
        filterMemberships.removeValue(forKey: collection)
        stackMembers.removeValue(forKey: collection)
        stackSummaries.removeValue(forKey: collection)
        snapshotRevisions.removeValue(forKey: collection)
        viewerSnapshotRevisions.removeValue(forKey: collection)
        timelineVerifications.removeValue(forKey: collection)
        collectionErrors.removeValue(forKey: collection)
        timelineDenials.remove(collection)
        browserSelectionStates.removeValue(forKey: collection)
    }

    /// Registers a location-filtered collection for the given records and returns its
    /// descriptor, or nil without a repository.
    func openMapFilter(itemIDs: [Int64],
                       locationRevision: LocationIndexRevision) async -> PhotoCollectionDescriptor? {
        guard let repository else { return nil }
        do {
            let registration = try await repository.registerMapFilter(
                itemIDs: itemIDs, locationRevision: locationRevision
            )
            let source = await repository.mediaCollection(for: registration.descriptor)
            registerSessionCollection(registration.descriptor, snapshot: registration.snapshot, authority: registration.authority, source: source)
            return registration.descriptor
        } catch {
            collectionErrors[.library(.personal)] = reportedFailure(error, operation: "Session collection registration")
            return nil
        }
    }

    func closeMapFilter(_ collection: PhotoCollectionDescriptor) async {
        if let repository { await repository.unregisterMapFilter(collection) }
        unregisterSessionCollection(collection)
    }

    func startCollectionFetchIfNeeded(_ collection: PhotoCollectionDescriptor,
                                              reason: TimelineUpdateReason = .authoritativeLoad,
                                              quiet: Bool = false) {
        observeTimelineRefreshes(collection)
        guard let repository, collectionFetchTasks[collection] == nil else { return }
        collectionFetchTasks[collection] = Task { [weak self] in
            let started = ContinuousClock.now
            var events = 0
            for await event in await repository.timeline(collection: collection) {
                guard !Task.isCancelled else { return }
                if let folder = collection.folderID {
                    events += 1
                    SynologyDiagnostics.folders.info("timeline folder=\(folder, privacy: .public) event=\(events, privacy: .public) elapsed=\(String(describing: ContinuousClock.now - started), privacy: .public)")
                }
                await self?.receive(event, collection: collection, reason: reason, quiet: quiet)
            }
        }
    }

    /// Receives the timelines the repository publishes after local writes: expected results
    /// (for example, removed items) and their read-backs.
    private func observeTimelineRefreshes(_ collection: PhotoCollectionDescriptor) {
        guard let repository else { return }
        observeItemChanges(of: repository)
        guard refreshTasks[collection] == nil else { return }
        refreshTasks[collection] = Task { [weak self] in
            for await event in await repository.timelineRefreshes(collection: collection) {
                guard !Task.isCancelled else { return }
                await self?.receive(event, collection: collection, reason: .favoriteMutationRefresh)
            }
        }
    }

    func selectionState(for collection: PhotoCollectionDescriptor) -> BrowserSelectionState {
        browserSelectionStates[collection] ?? BrowserSelectionState()
    }

    func setSelectionState(_ state: BrowserSelectionState, for collection: PhotoCollectionDescriptor) {
        browserSelectionStates[collection] = state
    }

    func installBrowserCommands(snapshot: BrowserCommandSnapshot, handler: ((BrowserSelectionCommand) -> Void)?) {
        let active = snapshot.active
        let owner = snapshot.owner
        let passive = passiveBrowserSnapshots[snapshot.collection]
        passiveBrowserSnapshots[snapshot.collection] = snapshot
        if snapshot.collection == displayedBrowserCollection,
           passive?.indexFingerprint != snapshot.indexFingerprint || passive?.selectedOrdinals != snapshot.selectedOrdinals
            || passive?.knownItemIDsByOrdinal != snapshot.knownItemIDsByOrdinal {
            browserSelectionRevision &+= 1
        }
        if active { browserCommandOwner = owner }
        else if browserCommandOwner != nil && browserCommandOwner != owner { return }
        let canOpen = active && snapshot.canOpen
        if browserCommandsActive != active { browserCommandsActive = active }
        if canOpenSelectedPhoto != canOpen { canOpenSelectedPhoto = canOpen }
        browserCommandHandler = active ? handler : nil
        let previous = browserCommandSnapshot
        browserCommandSnapshot = active ? snapshot : .inactive
        if active, browserCommandCollection != snapshot.collection { browserCommandCollection = snapshot.collection }
        if previous.collection != browserCommandSnapshot.collection || previous.indexFingerprint != browserCommandSnapshot.indexFingerprint
            || previous.selectedOrdinals != browserCommandSnapshot.selectedOrdinals
            || (previous.timeline == nil) != (browserCommandSnapshot.timeline == nil)
            || (previous.authority == nil) != (browserCommandSnapshot.authority == nil) {
            browserSelectionRevision &+= 1
        }
        let hasSelection = active && !snapshot.selectedOrdinals.isEmpty
        if browserHasSelection != hasSelection { browserHasSelection = hasSelection }
        if active { lastActiveBrowserSnapshot = snapshot }
        updateBrowserFavoriteAvailability()
        refreshBrowserSelectionFavorite()
        if !active { browserCommandOwner = nil }
    }

    func installBrowserCommands(
        owner: UUID,
        active: Bool,
        canOpen: Bool,
        canToggleFavorite: Bool = false,
        collection: PhotoCollectionDescriptor,
        selectedOrdinals: IndexSet = IndexSet(),
        handler: ((BrowserSelectionCommand) -> Void)? = nil
    ) {
        let snapshot = BrowserCommandSnapshot(
            owner: owner,
            active: active,
            canOpen: canOpen,
            canToggleFavorite: canToggleFavorite,
            collection: collection,
            indexFingerprint: nil,
            selectionGeneration: nil,
            selectedOrdinals: selectedOrdinals,
            knownItemIDsByOrdinal: [:]
        )
        installBrowserCommands(snapshot: snapshot, handler: handler)
    }

    /// The files of the browser selection, counting every file of a selected stack.
    var browserSelectionFileCount: Int {
        fileCount(of: browserCommandSnapshot.selectedOrdinals, in: browserCommandSnapshot.collection)
    }

    var canToggleFavorite: Bool {
        if activeViewer != nil {
            return canToggleViewerFavorite
        } else {
            return canToggleBrowserFavorite
        }
    }

    func updateBrowserFavoriteAvailability() {
        let available = browserCommandsActive && capabilities(for: browserCommandSnapshot.collection).allowsSpaceItemActions &&
            browserCommandSnapshot.canToggleFavorite &&
            browserHasSelection &&
            pendingFavoriteConfirmation == nil &&
            timelineVerified(for: browserCommandSnapshot.collection)
        if canToggleBrowserFavorite != available { canToggleBrowserFavorite = available }
    }

    func performBrowserCommand(_ command: BrowserSelectionCommand) {
        guard browserCommandsActive else { return }
        browserCommandHandler?(command)
    }

    func installBackHandler(_ handler: (() -> Void)?) {
        backHandler = handler
        if canNavigateBack != (handler != nil) { canNavigateBack = handler != nil }
    }

    func navigateBack() {
        guard canNavigateBack else { return }
        backHandler?()
    }

    func openPlace(_ id: Int64, space: PhotoSpace) {
        openPlaceHandler?(id, space)
    }

    func setActiveViewer(_ viewer: PhotoViewerPresentation?) {
        activeViewer = viewer
        if viewer == nil { installViewerCloseHandler(nil) }
        updateViewerCommands()
    }

    func installViewerCloseHandler(_ handler: (() -> Void)?) {
        viewerCloseHandler = handler
        if canCloseViewer != (handler != nil) { canCloseViewer = handler != nil }
    }

    func closeViewer() {
        guard canCloseViewer else { return }
        viewerCloseHandler?()
    }

    func updateViewerCommands() {
        canToggleViewerFavorite = activeViewer.map { capabilities(for: $0.collection).allowsSpaceItemActions && $0.canToggleFavorite } ?? false
        updateViewerShortcutSnapshot()
    }

    struct ViewerShortcutKey: Equatable {
        let viewer: ObjectIdentifier
        let collection: PhotoCollectionDescriptor
        let fingerprint: String
        let ordinal: Int
        let itemID: Int64
    }

    /// Rebuilds the viewer's album selection only when the shown photo changes; the viewer's
    /// state changes far more often (image loads).
    private func updateViewerShortcutSnapshot() {
        var key: ViewerShortcutKey?
        if let viewer = activeViewer, let state = viewer.state, state.metadataVerified, state.allowNetwork, let item = state.item {
            key = ViewerShortcutKey(viewer: ObjectIdentifier(viewer), collection: viewer.collection, fingerprint: viewer.index.fingerprint,
                                    ordinal: state.desiredLocation.ordinal, itemID: item.id)
        }
        guard key != viewerShortcutKey else { return }
        viewerShortcutKey = key
        viewerShortcutSnapshot = key.flatMap {
            viewerAlbumSnapshot(collection: $0.collection, fingerprint: $0.fingerprint, ordinal: $0.ordinal, itemID: $0.itemID)
        }
        viewerShortcutRevision &+= 1
    }

    func toggleViewerFavorite() {
        performOnShownPhoto("Favorite", if: { self.canToggleViewerFavorite }) { [weak self] in
            self?.activeViewer?.toggleFavorite()
            self?.updateViewerCommands()
        }
    }

    /// Runs a command on the viewer photo, or on the browser selection while no viewer is open. A
    /// command given while the viewer moves to another photo waits for that photo, and is reported
    /// if it cannot run on it.
    func performOnShownPhoto(_ name: String, if canPerform: @escaping () -> Bool, _ command: @escaping () -> Void) {
        guard let viewer = activeViewer, viewer.isMoving else {
            if canPerform() { command() }
            return
        }
        viewer.afterMove { [weak self, weak viewer] in
            guard let self else { return }
            updateViewerCommands()
            if activeViewer === viewer, canPerform() { command() }
            else { reportUnverified(name, message: "The photo was not loaded yet. Try again.") }
        }
    }

    func downloadSelection(_ selection: BrowserCommandSnapshot, kind: PhotoDownloadKind, choose: Bool, files: PhotoFileKind? = nil) {
        guard capabilities(for: selection.collection).allowsDownloads, let repository, let captured = selection.captureSelection(timeline: selection.timeline) else { return }
        session.downloads.start(repository: repository, source: .selection(captured), kind: kind, choose: choose, files: files)
    }

    /// Edits `photo` itself when given, in the collection a filtered view derives from, or else the
    /// selected photo and its stack once they are verified.
    func editSelection(_ selection: BrowserCommandSnapshot, photo: PhotoItem?, application: URL, files: PhotoFileKind? = nil) {
        guard capabilities(for: selection.collection).allowsPersonalActions, let repository, let timeline = selection.timeline else { return }
        if let photo {
            session.downloads.edit(repository: repository, snapshot: nil, selection: nil, item: photo,
                                   collection: sessionSources[selection.collection] ?? selection.collection,
                                   applicationURL: application, files: files)
            return
        }
        session.downloads.edit(repository: repository, snapshot: timeline, selection: selection,
                               item: nil, collection: selection.collection, applicationURL: application, files: files)
    }

    func editViewerItem(_ item: PhotoItem, repository: CachedPhotosRepository, collection: PhotoCollectionDescriptor,
                        application: URL, files: PhotoFileKind? = nil) {
        session.downloads.edit(repository: repository, snapshot: nil, selection: nil,
                               item: item, collection: collection, applicationURL: application, files: files)
    }

    func downloadViewerItem(_ item: PhotoItem, repository: CachedPhotosRepository, collection: PhotoCollectionDescriptor,
                            kind: PhotoDownloadKind, choose: Bool, files: PhotoFileKind? = nil) {
        session.downloads.start(repository: repository, source: .item(item, collection: collection), kind: kind,
                                choose: choose, files: files)
    }

    // MARK: - Lifecycle

    /// Stops observing the repository and cancels this model's work, for sign-out or an
    /// account switch. The session's `end()` and the repository's `shutdown()` follow.
    func end() {
        var tasks: [Task<Void, Never>?] = [
            itemDeletionTask, albumOperationTask, pendingCollectionAnnouncement, favoriteStateTask,
            thumbnailRotationTask, favoriteWriteTail, annotationWriteTail, albumWriteTail, authenticationTask, reachabilityTask, albumsTask,
            incomingAlbumsTask, metadataResetTask, albumSharingObservationTask, mapFilterInvalidationTask,
            sharedSpaceAccessTask
        ]
        tasks += favoriteObserverTasks.map { $0 }
        tasks += refreshTasks.values.map { $0 }
        tasks += collectionFetchTasks.values.map { $0 }
        for task in tasks { task?.cancel() }
        favoriteObserverTasks.removeAll()
        refreshTasks.removeAll()
        collectionFetchTasks.removeAll()
        favoriteConfirmationReply?.resume(returning: false)
        favoriteConfirmationReply = nil
        session.end()
    }

    func load() async {
        guard !started else { return }
        started = true
        isLoading = true
        collectionErrors.removeAll()
        do {
            let repository = try session.start()
            if self.repository !== repository { self.repository = repository }
            presentationNamespace = repository.namespace
            try await repository.setConfiguredThumbnailSize(preferences.thumbnailSize)
            Task { [weak self] in await self?.applySharedBudget() }
            if albumSharingObservationTask == nil {
                albumSharingObservationTask = Task { [weak self] in
                    for await _ in await repository.albumSharingChanges() {
                        guard !Task.isCancelled, let self else { return }
                        self.albumsTask?.cancel()
                        self.albumsTask = nil
                        self.albumsVerified = false
                        if self.albumListRequested { self.startAlbumListFetchIfNeeded() }
                    }
                }
            }
            if metadataResetTask == nil {
                metadataResetTask = Task { [weak self] in
                    for await revision in await repository.metadataCacheResets() {
                        guard !Task.isCancelled else { return }
                        guard revision > 0 else { continue }
                        self?.handleMetadataInvalidation(revision)
                    }
                }
            }
            if mapFilterInvalidationTask == nil {
                mapFilterInvalidationTask = Task { [weak self] in
                    for await collection in await repository.mapFilterInvalidations() {
                        guard !Task.isCancelled else { return }
                        self?.handleMapFilterInvalidation(collection)
                    }
                }
            }
            if authenticationTask == nil {
                authenticationTask = Task { [weak self] in
                    for await status in await repository.authentication() {
                        guard !Task.isCancelled else { return }
                        self?.authenticationStatus = status
                    }
                }
            }
            if reachabilityTask == nil {
                reachabilityTask = Task { [weak self] in
                    for await reachable in await repository.reachability() {
                        guard !Task.isCancelled else { return }
                        self?.nasReachable = reachable
                    }
                }
            }
            for collection in PhotoCollectionDescriptor.bootstrapCollections { observeTimelineRefreshes(collection) }
            if albumListRequested { startAlbumListFetchIfNeeded() }
            for collection in openedCollections {
                startCollectionFetchIfNeeded(collection)
            }
            for collection in PhotoCollectionDescriptor.bootstrapCollections {
                startCollectionFetchIfNeeded(collection)
            }
            for collection in PhotoCollectionDescriptor.bootstrapCollections {
                await collectionFetchTasks[collection]?.value
            }
            await refreshUsage()
        } catch {
            collectionErrors[.library(.personal)] = reportedFailure(error, operation: "Startup")
        }
        isLoading = false
    }

    func receiveAlbums(_ event: ResourceEvent<[AlbumSummary]>, incoming: Bool) {
        switch event {
        case .value(let list, let verified):
            if incoming { receivedIncomingAlbums = list; incomingAlbumsVerified = verified }
            else { ownedAlbums = list; ownedAlbumsVerified = verified }
            let combined = ownedAlbums + receivedIncomingAlbums
            let combinedVerified = ownedAlbumsVerified && incomingAlbumsVerified
            // Never expose a provisional replacement under the preceding list’s authority.
            // Unchanged values are not reassigned: each publish re-renders the whole window.
            if albums != combined {
                if albumsVerified { albumsVerified = false }
                albums = combined
            }
            if albumsVerified != combinedVerified { albumsVerified = combinedVerified }
            if verified {
                setAlbumListError(nil, incoming: incoming)
                if incoming {
                    for collection in openedCollections where collection.incomingAlbumIdentity != nil {
                        collectionFetchTasks.removeValue(forKey: collection)?.cancel()
                        startCollectionFetchIfNeeded(collection)
                    }
                }
            }
        case .failure(let message):
            setAlbumListError(message.localizedDescription, incoming: incoming)
        }
    }

    private func setAlbumListError(_ error: String?, incoming: Bool) {
        if incoming {
            if incomingAlbumsError != error { incomingAlbumsError = error }
        } else if ownedAlbumsError != error { ownedAlbumsError = error }
    }

    func receive(_ event: ResourceEvent<TimelineSnapshot>, collection: PhotoCollectionDescriptor,
                         reason: TimelineUpdateReason = .authoritativeLoad, quiet: Bool = false) async {
        var authority: PhotoSelectionAuthority?
        let shown = snapshots[collection]
        switch event {
        case .value(let snapshot, _):
            authority = await repository?.selectionAuthority(collection: collection, snapshot: snapshot)
        case .failure:
            // A failed read-back of a local write keeps the timeline but outdates its authority.
            if let shown { authority = await repository?.selectionAuthority(collection: collection, snapshot: shown) }
        }
        // No suspension below: the flag covers exactly this event's writes.
        quietCollectionUpdates = quiet
        defer { quietCollectionUpdates = false }
        switch event {
        case .value(let snapshot, let verified):
            selectionAuthorities[collection] = authority
            let changed = snapshots[collection]?.sections != snapshot.sections
            if reason == .favoriteMutationRefresh || changed {
                snapshots[collection] = snapshot
                snapshotRevisions[collection, default: 0] += 1
                if changed, reason == .authoritativeLoad {
                    viewerSnapshotRevisions[collection, default: 0] += 1
                }
            }
            // App-wide warming streams many collections; unchanged values are not reassigned.
            if timelineVerifications[collection] != verified { timelineVerifications[collection] = verified }
            if verified, collectionErrors[collection] != nil { collectionErrors.removeValue(forKey: collection) }
            if verified, timelineDenials.contains(collection) { timelineDenials.remove(collection) }
            if verified, collection.space == .shared, sharedSpaceAccessDenied { sharedSpaceAccessDenied = false }
            updateBrowserFavoriteAvailability()
        case .failure(let message):
            if let authority, authority != selectionAuthorities[collection], snapshots[collection]?.sections == shown?.sections {
                selectionAuthorities[collection] = authority
                collectionStateChanged()
            }
            let description = message.localizedDescription
            if collectionErrors[collection] != description { collectionErrors[collection] = description }
            if [.library(.shared), .favorites(.shared)].contains(collection), case .server(.api(801)) = message,
               !timelineDenials.contains(collection) || sharedSpaceAccessStale {
                timelineDenials.insert(collection)
                checkSharedSpaceAccess()
            }
            updateBrowserFavoriteAvailability()
        }
    }

    /// 801 also answers folder-only accounts, so only the NAS's permission setting can say
    /// that Shared Space is closed to this account. A failed check leaves the state unchanged.
    private func checkSharedSpaceAccess() {
        guard let repository else { return }
        sharedSpaceAccessStale = false
        sharedSpaceAccessTask?.cancel()
        sharedSpaceAccessTask = Task { [weak self] in
            let access = try? await repository.sharedSpaceAccess()
            guard let self, !Task.isCancelled else { return }
            if let access, self.sharedSpaceAccessDenied != (access == .noAccess) {
                self.sharedSpaceAccessDenied = access == .noAccess
            }
            self.sharedSpaceAccessTask = nil
        }
    }

    func reload() async {
        guard !isLoading else { return }
        isLoading = true
        albumsTask?.cancel()
        albumsTask = nil
        incomingAlbumsTask?.cancel()
        incomingAlbumsTask = nil
        ownedAlbumsVerified = false
        incomingAlbumsVerified = false
        albumsVerified = false
        ownedAlbumsError = nil; incomingAlbumsError = nil
        for task in collectionFetchTasks.values { task.cancel() }
        collectionFetchTasks.removeAll()
        if let repository { await repository.retryAuthentication() }
        sharedSpaceAccessStale = true
        retryRevision += 1
        started = false
        await load()
    }

    /// Reads changes from the NAS now and reloads open views. A failed sign-in or an
    /// unloaded library is retried from the start instead.
    func refresh() async {
        guard let repository, !isRefreshing, !isLoading else { return }
        if !started || authenticationFailed || error(for: .library(.personal)) != nil {
            refreshFailure = nil
            await reload()
            return
        }
        isRefreshing = true
        sharedSpaceAccessStale = true
        defer {
            isRefreshing = false
            folderRefreshRevision &+= 1
            collectionIndexRevision &+= 1
        }
        let handle = activity.begin(.refresh, retry: { [weak self] _ in
            guard let self else { return false }
            Task { await self.refresh() }
            return true
        })
        do {
            try await repository.refreshMetadata()
            refreshFailure = nil
            handle.succeed()
            activity.resolveFailures(of: .refresh)
            resubscribeAfterRefresh()
        } catch {
            activity.resolveFailures(of: .refresh)
            refreshFailure = handle.fail(error, operation: "Refresh")
        }
    }

    /// Checks the NAS session after a long break, when the user returns to the app.
    func renewIdleSession() {
        guard let repository else { return }
        Task { await repository.renewIdleSession() }
    }

    /// Posts a notice when the NAS becomes unavailable and when it is reachable again. A failed
    /// Refresh is already reported as a failure, so it gets no lost-connection notice of its own.
    func noteConnectionState() {
        let state = connectionState
        guard state != lastConnectionState else { return }
        lastConnectionState = state
        switch state {
        case .connected:
            activity.connectionIsHealthy = true
            hasConnected = true
            if connectionLossNoticed {
                connectionLossNoticed = false
                activity.notice("Connected to the NAS again", key: "connection")
            }
        case .degraded(let label, let detail), .failed(let label, let detail):
            activity.connectionIsHealthy = false
            let onlyRefreshFailed = refreshFailure != nil && error(for: .library(.personal)) == nil
            if case .degraded = state, onlyRefreshFailed { return }
            if case .unreachable = authenticationStatus, !hasConnected { return }
            guard !connectionLossNoticed else { return }
            connectionLossNoticed = true
            activity.notice(label, detail: "\(detail) Showing cached content.", key: "connection")
        case .connecting:
            break
        }
    }


    /// Reloads what a deletion can change without clearing anything: the open collections it
    /// affected, the album list, folders, the People/Subjects/Tags lists and the cache size.
    /// Collections of the other space and untouched albums keep their streams.
    func reloadAfterItemDeletion(_ impact: ItemDeletionImpact) async {
        let restarted = resubscribeAfterRefresh(where: impact.affects)
        SynologyDiagnostics.mutations.info("Deletion reload space=\(impact.space.rawValue, privacy: .public) restarted=\(restarted, privacy: .public) cached-first collection streams, albums=\(impact.albumIDs.count, privacy: .public)")
        folderRefreshRevision &+= 1
        collectionIndexRevision &+= 1
        await refreshUsage()
    }

    /// Re-runs the album list and the collection streams that `include` accepts (every one for
    /// Refresh) without clearing what they show. Each starts from its cached value, which equals
    /// the current one, and merges the re-read result. Returns the number of collections restarted.
    @discardableResult
    private func resubscribeAfterRefresh(where include: (PhotoCollectionDescriptor) -> Bool = { _ in true }) -> Int {
        albumsTask?.cancel()
        albumsTask = nil
        incomingAlbumsTask?.cancel()
        incomingAlbumsTask = nil
        if albumListRequested { startAlbumListFetchIfNeeded() }
        let collections = openedCollections.union(PhotoCollectionDescriptor.bootstrapCollections)
        var restarted = 0
        for collection in collections where !collection.isSessionDerived && include(collection) {
            collectionFetchTasks.removeValue(forKey: collection)?.cancel()
            startCollectionFetchIfNeeded(collection)
            restarted += 1
        }
        return restarted
    }

    /// Gives the open account what the other accounts leave of the shared maximum, trimming
    /// the least recently opened accounts when they leave less than it already holds.
    /// Runs when the account loads and when the maximum changes; the latest call wins.
    func applySharedBudget() async {
        guard let repository else { return }
        sharedBudgetRevision &+= 1
        let revision = sharedBudgetRevision
        let budget = preferences.budgetBytes
        let thumbnailSize = preferences.thumbnailSize
        guard let root = repository.sharedCacheRoot else {
            try? await repository.setBudget(budget)
            return
        }
        let namespace = repository.namespace
        let plan = await Task.detached(priority: .utility) {
            await SharedCacheBudget.apply(budget: budget, openNamespace: namespace, thumbnailSize: thumbnailSize, root: root)
        }.value
        for trim in plan.trims {
            let name = trim.account.displayName ?? "another account"
            activity.notice("Cache reduced",
                            detail: "Cached data for \(name) was reduced to stay within the maximum size.",
                            key: "cache-budget-\(trim.account.namespace)")
        }
        guard sharedBudgetRevision == revision, self.repository === repository else { return }
        try? await repository.setBudget(plan.openAllowance)
        await refreshUsage()
        cacheInventoryRevision &+= 1
    }

    func refreshUsage() async {
        if let repository {
            let usage = (try? await repository.usage()) ?? 0
            if cacheUsage != usage { cacheUsage = usage }
        }
    }

    func clearImageCache() async {
        guard let repository, !cacheResetInProgress else { return }
        cacheResetInProgress = true
        cacheResetError = nil
        defer { cacheResetInProgress = false }
        do {
            try await repository.clearImageCache()
            DecodedImages.shared.clear()
            await refreshUsage()
        } catch {
            cacheResetError = reportedFailure(error, operation: "Image cache clear")
        }
    }

    func clearMetadataCache() async {
        guard let repository, !cacheResetInProgress else { return }
        cacheResetInProgress = true
        cacheResetError = nil
        defer { cacheResetInProgress = false }
        do {
            try await repository.clearMetadataCache()
            await refreshUsage()
        } catch {
            cacheResetError = reportedFailure(error, operation: "Metadata cache clear")
        }
    }

    func revalidateAllMetadata() async {
        guard let repository, !cacheResetInProgress else { return }
        cacheResetInProgress = true
        cacheResetError = nil
        defer { cacheResetInProgress = false }
        do {
            try await repository.revalidateAllMetadata()
        } catch {
            cacheResetError = reportedFailure(error, operation: "Metadata revalidation")
        }
    }

    func handleMetadataInvalidation(_ revision: UInt64) {
        guard revision > metadataInvalidationRevision else { return }
        albumsTask?.cancel()
        albumsTask = nil
        incomingAlbumsTask?.cancel()
        incomingAlbumsTask = nil
        ownedAlbums = []
        receivedIncomingAlbums = []
        ownedAlbumsVerified = false
        incomingAlbumsVerified = false
        for task in collectionFetchTasks.values { task.cancel() }
        collectionFetchTasks.removeAll()
        let affected = Set(snapshots.keys).union(PhotoCollectionDescriptor.bootstrapCollections)
        snapshots.removeAll()
        selectionAuthorities.removeAll()
        sessionSources.removeAll()
        stackedSources.removeAll()
        filterAuthorities.removeAll()
        filterMemberships.removeAll()
        stackMembers.removeAll()
        stackSummaries.removeAll()
        for collection in affected {
            snapshotRevisions[collection, default: 0] += 1
            viewerSnapshotRevisions[collection, default: 0] += 1
        }
        timelineVerifications.removeAll()
        collectionErrors.removeAll()
        albumsVerified = false
        albums = []
        ownedAlbumsError = nil; incomingAlbumsError = nil
        browserSelectionStates.removeAll()
        answerFavoriteConfirmation(false)
        metadataInvalidationRevision = revision
        updateBrowserFavoriteAvailability()

        guard repository != nil else { return }
        for collection in PhotoCollectionDescriptor.bootstrapCollections {
            startCollectionFetchIfNeeded(collection)
        }
        for collection in openedCollections {
            startCollectionFetchIfNeeded(collection)
        }
        if albumListRequested { startAlbumListFetchIfNeeded() }
        Task { [weak self] in await self?.refreshUsage() }
    }

    func handleMapFilterInvalidation(_ collection: PhotoCollectionDescriptor) {
        guard collection.isMapFilter, snapshots[collection] != nil else { return }
        unregisterSessionCollection(collection)
        invalidatedMapFilter = collection
        mapFilterInvalidationRevision &+= 1
        updateBrowserFavoriteAvailability()
    }
}
