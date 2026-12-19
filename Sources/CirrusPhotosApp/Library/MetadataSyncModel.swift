import SwiftUI
import Combine
import Foundation
import Network
import PhotoCache
import SynologyAPI

/// Reads every metadata page of the persistent collections and every folder once per
/// run, in the background. Discovery runs alongside loading: each target is queued as
/// soon as its timeline is known, library targets first, so changed library pages load
/// at once while albums and folders are still being found. Pages already verified,
/// including those proven unchanged by Diff reconciliation, finish without a request;
/// the rest are fetched at prefetch priority so visible work always goes first. The
/// collection on screen is loaded before the others and preempts the one in progress. Starts once Library and
/// Favorites timelines are verified. When the timeline of Library, Favorites or an owned album
/// changes, only that collection is queued again, at the front, and read once more in the
/// running pass or in a load of its own; only a metadata reset starts a full pass again.
/// While the NAS cannot be reached, loading and discovery pause in place and resume when
/// it answers again, probing it with a growing delay meanwhile. Failed sections and
/// collections are retried with backoff, and sooner when the network path comes back,
/// until every target is verified.
@MainActor
final class MetadataSyncModel: ObservableObject {
    struct Progress: Equatable {
        var total = 0
        var verified = 0
        var failed = 0
        var running = false
        var currentTitle: String?
        /// Set while waiting before the next retry round.
        var nextRetry: Date?
        /// Set while the sync waits for the NAS to answer again.
        var paused = false
        var discovery = Discovery()
    }

    /// Collections found so far this pass, and how many of them have been checked.
    struct Discovery: Equatable {
        var known = 0
        var checked = 0
        var running = true
    }

    /// One sync target. `queued` targets wait for the ones before them.
    struct CollectionProgress: Equatable {
        enum State: Equatable { case queued, running, done }
        var total: Int
        var verified = 0
        var failed = 0
        var state = State.queued
    }

    /// Totals across every target discovered in the current sync run.
    @Published private(set) var progress = Progress()
    /// Progress of each target of the current sync run.
    @Published private(set) var collections: [PhotoCollectionDescriptor: CollectionProgress] = [:]

    private struct Target {
        let collection: PhotoCollectionDescriptor
        let snapshot: TimelineSnapshot
        let title: String
    }
    private enum Outcome { case verified, incomplete, preempted, paused, cancelled }

    private weak var library: LibraryModel?
    /// Identifies the current library observation; a new library supersedes the old loop.
    private var libraryObservation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var taskID: UUID?
    private var loaders: [TimelineSectionCacheLoader] = []
    /// Discovered targets of the current pass waiting to load.
    private var pending: [Target] = []
    /// Wakes the loading loop when a target is queued or the shown collection changes.
    private var pendingSignal: AsyncStream<Void>.Continuation?
    /// Library-discovered targets whose timeline revisions requeue them.
    private var baseTargets: [TimelineWarmingTarget] = []
    /// The collection the loading loop is reading now.
    private var loadingCollection: PhotoCollectionDescriptor?
    /// Set when `loadingCollection` was requeued with a newer timeline; its load stops.
    private var loadingIsStale = false
    /// While requeued collections load outside a pass, the collections the Activity entry counts.
    private var drainScope: Set<PhotoCollectionDescriptor>?
    /// Collections fully verified this run; later passes skip them.
    private var verifiedCollections: Set<PhotoCollectionDescriptor> = []
    /// Collections whose timeline or pages could not be read this pass; retried next pass. The
    /// shown collection no longer preempts the others once it is here.
    private var unavailableCollections: Set<PhotoCollectionDescriptor> = []
    private var focus: PhotoCollectionDescriptor?
    private var focusChanges = 0
    private var started = false
    private var startedInvalidationRevision: UInt64 = 0
    /// The Activity entry while a pass runs. It has no cancel action and, while running,
    /// cannot be dismissed; it is discarded when the pass ends, so it never enters History.
    private var activityHandle: ActivityHandle?
    private var lastActivityStatus: ContinuousClock.Instant?
    private static let activityStatusInterval: Duration = .seconds(1)
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable = true
    private var networkReturns = 0
    private static let firstRetryDelay: Duration = .seconds(30)
    private static let maximumRetryDelay: Duration = .seconds(600)
    /// False while the NAS cannot be reached; loading and discovery wait until it answers.
    private var nasReachable = true
    /// Raised each time the NAS answers again after being unreachable.
    private var nasReturns = 0
    private var reachabilityTask: Task<Void, Never>?
    private weak var reachabilityRepository: CachedPhotosRepository?
    /// Loading and discovery each wait for the NAS on their own; the sync is paused while either does.
    private var pauseWaiters = 0
    private var nextProbe: ContinuousClock.Instant?
    private var probeDelay: Duration
    private let firstProbeDelay: Duration
    private static let maximumProbeDelay: Duration = .seconds(120)
    static let pausedStatus = "Paused because the NAS can't be reached"

    init(firstProbeDelay: Duration = .seconds(10)) {
        self.firstProbeDelay = firstProbeDelay
        probeDelay = firstProbeDelay
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.receiveNetwork(available: available) }
        }
        pathMonitor.start(queue: .main)
    }

    deinit { pathMonitor.cancel() }

    private func receiveNetwork(available: Bool) {
        if available && !networkAvailable {
            networkReturns += 1
            if let repository = library?.repository { Task { await repository.networkPathReturned() } }
            // After a wake the network can return later than the app's own check.
            if NSApplication.shared.isActive { library?.renewIdleSession() }
        }
        networkAvailable = available
    }

    private func observeReachability(_ repository: CachedPhotosRepository) {
        guard reachabilityRepository !== repository || reachabilityTask == nil else { return }
        reachabilityTask?.cancel()
        reachabilityRepository = repository
        nasReachable = true
        reachabilityTask = Task { [weak self] in
            for await reachable in await repository.reachability() {
                guard let self, !Task.isCancelled else { return }
                self.applyReachability(reachable)
            }
        }
    }

    private func applyReachability(_ reachable: Bool) {
        guard reachable != nasReachable else { return }
        nasReachable = reachable
        if reachable { nasReturns += 1 }
    }

    /// Asks the repository after a failed read: its value can be newer than the observed one.
    private func nasIsUnreachable(_ repository: CachedPhotosRepository) async -> Bool {
        applyReachability(await repository.isReachable)
        return !nasReachable
    }

    /// Returns at once while the NAS is reachable. Otherwise waits until it answers, probing it
    /// with a growing delay and at once when the network path returns, since nothing else may
    /// ask it meanwhile.
    private func waitUntilReachable() async {
        guard !nasReachable, !Task.isCancelled else { return }
        pauseWaiters += 1
        if pauseWaiters == 1 {
            SynologyDiagnostics.metadataSync.info("Sync paused: the NAS cannot be reached")
            progress.paused = true
            probeDelay = firstProbeDelay
            nextProbe = ContinuousClock.now + probeDelay
            updateActivityStatus(force: true)
        }
        defer {
            pauseWaiters -= 1
            if pauseWaiters == 0 {
                nextProbe = nil
                if !Task.isCancelled {
                    progress.paused = false
                    SynologyDiagnostics.metadataSync.info("Sync resumed: the NAS answers again")
                    updateActivityStatus(force: true)
                }
            }
        }
        var paths = networkReturns
        while !Task.isCancelled, !nasReachable {
            if networkReturns != paths || nextProbe.map({ ContinuousClock.now >= $0 }) ?? true {
                paths = networkReturns
                probeDelay = min(probeDelay * 2, Self.maximumProbeDelay)
                nextProbe = ContinuousClock.now + probeDelay
                if let repository = library?.repository {
                    await repository.probeReachability()
                    applyReachability(await repository.isReachable)
                }
                continue
            }
            try? await Task.sleep(for: min(firstProbeDelay, .seconds(1)))
        }
    }

    func configure(library: LibraryModel) {
        guard self.library !== library else { return }
        self.library = library
        libraryObservation &+= 1
        observeLibrary(libraryObservation)
    }

    /// Re-checks whenever library state read by the check changes. Every library property
    /// the check depends on must be tracked: a guard that returns on an untracked read
    /// registers no dependency, and the check would never run again.
    private func observeLibrary(_ observation: UInt64) {
        guard observation == libraryObservation else { return }
        withObservationTracking {
            startOrRestartIfNeeded()
        } onChange: { [weak self] in
            Task { @MainActor in
                await Task.yield()
                self?.observeLibrary(observation)
            }
        }
    }

    /// The collection on screen. Session-derived collections are ignored.
    func setFocus(_ collection: PhotoCollectionDescriptor?) {
        let next = collection.flatMap { $0.isSessionDerived ? nil : $0 }
        guard next != focus else { return }
        focus = next
        focusChanges += 1
        pendingSignal?.yield()
        // A finished run still loads a newly shown collection.
        if started, task == nil, let next, !verifiedCollections.contains(next) { startTask() }
    }

    private func startOrRestartIfNeeded() {
        guard let library, library.repository != nil,
              library.timelineVerified(for: .library(.personal)),
              library.timelineVerified(for: .favorites(.personal)) else {
            // A metadata reset or revalidation withdraws verification; begin again once timelines return.
            if started, library?.metadataInvalidationRevision != startedInvalidationRevision { stopAfterReset() }
            return
        }
        if let repository = library.repository { observeReachability(repository) }
        if started, library.metadataInvalidationRevision != startedInvalidationRevision { stopAfterReset() }
        if started {
            // Reads every base target's revision, so any later change re-runs this check.
            let changed = baseTargets.filter { library.snapshotRevision(for: $0.collection) != $0.revision }
            if !changed.isEmpty { requeue(changed, library: library) }
            return
        }
        started = true
        startedInvalidationRevision = library.metadataInvalidationRevision
        startTask()
    }

    /// A metadata reset withdrew this run's verification; the next start runs a full pass.
    private func stopAfterReset() {
        SynologyDiagnostics.metadataSync.info("Sync stopped after a metadata reset; a full discovery pass follows once Library and Favorites are verified")
        stop()
        started = false
    }

    private var includeSharedSpace: Bool {
        UserDefaults.standard.object(forKey: AppPreferences.Key.warmingIncludesSharedSpace) as? Bool ?? true
    }

    private func startTask() {
        let includeSharedSpace = self.includeSharedSpace
        SynologyDiagnostics.metadataSync.info("Sync started full discovery includeSharedSpace=\(includeSharedSpace, privacy: .public)")
        let id = UUID()
        taskID = id
        task = Task { [weak self] in
            await self?.run(includeSharedSpace: includeSharedSpace)
            self?.finishTask(id)
        }
    }

    /// Loads requeued collections without discovery. An incomplete load continues as
    /// full passes with backoff, which skip the collections verified this run.
    private func startDrainTask() {
        let includeSharedSpace = self.includeSharedSpace
        SynologyDiagnostics.metadataSync.info("Sync loading \(self.pending.count, privacy: .public) requeued collections without discovery")
        let id = UUID()
        taskID = id
        task = Task { [weak self] in
            guard let self else { return }
            if let repository = library?.repository, await !drainRequeued(repository), !Task.isCancelled {
                await run(includeSharedSpace: includeSharedSpace, retryFirst: true)
            }
            finishTask(id)
        }
    }

    /// A collection requeued after the loading loop ended is loaded on its own.
    private func finishTask(_ id: UUID) {
        guard taskID == id else { return }
        task = nil
        if !pending.isEmpty { startDrainTask() }
    }

    /// Queues collections whose timeline changed at the front, keeping the progress of every
    /// other collection. A collection being read stops and restarts with the new timeline.
    /// A collection whose new timeline is not verified yet keeps its stored revision, so the
    /// verified value requeues it.
    private func requeue(_ targets: [TimelineWarmingTarget], library: LibraryModel) {
        var queued = false
        for target in targets {
            let collection = target.collection
            guard library.timelineVerified(for: collection), let snapshot = library.snapshot(for: collection) else { continue }
            let revised = TimelineWarmingTarget(collection: collection, snapshot: snapshot,
                                                revision: library.snapshotRevision(for: collection), title: target.title)
            if let index = baseTargets.firstIndex(where: { $0.collection == collection }) { baseTargets[index] = revised }
            verifiedCollections.remove(collection)
            unavailableCollections.remove(collection)
            pending.removeAll { $0.collection == collection }
            pending.insert(Target(collection: collection, snapshot: snapshot, title: target.title), at: 0)
            collections[collection] = CollectionProgress(total: snapshot.sections.count)
            let restarts = loadingCollection == collection
            if restarts { loadingIsStale = true }
            SynologyDiagnostics.metadataSync.info("Sync requeued collection=\(collection.rawValue, privacy: .public) sections=\(snapshot.sections.count, privacy: .public) restartsRunningLoad=\(restarts, privacy: .public) fullPass=false")
            drainScope?.insert(collection)
            queued = true
        }
        guard queued else { return }
        recountProgress()
        pendingSignal?.yield()
        if task == nil { startDrainTask() }
    }

    /// Detaches from the library for sign-out or an account switch.
    func end() {
        library = nil
        libraryObservation &+= 1
        stop()
        started = false
        reachabilityTask?.cancel()
        reachabilityTask = nil
        reachabilityRepository = nil
        nasReachable = true
    }

    private func stop() {
        task?.cancel()
        task = nil
        let loaders = loaders
        Task { for loader in loaders { await loader.shutdown() } }
        self.loaders = []
        pending = []
        loadingCollection = nil
        loadingIsStale = false
        drainScope = nil
        endActivity()
        baseTargets = []
        verifiedCollections = []
        unavailableCollections = []
        progress = Progress()
        collections = [:]
    }

    /// Full passes until one completes. `retryFirst` waits the first delay before the first pass.
    private func run(includeSharedSpace: Bool, retryFirst: Bool = false) async {
        var delay = Self.firstRetryDelay
        var retry = retryFirst
        var reconnected = false
        var networkSince = networkReturns
        var nasSince = nasReturns
        while !Task.isCancelled {
            if retry {
                if !nasReachable {
                    if let library { beginActivity(library.activity) }
                    await waitUntilReachable()
                } else if !reconnected {
                    endActivity()
                    progress.running = false
                    progress.currentTitle = nil
                    progress.nextRetry = Date.now.addingTimeInterval(TimeInterval(delay.components.seconds))
                    await waitForRetry(delay, networkSince: networkSince, nasSince: nasSince)
                    delay = min(delay * 2, Self.maximumRetryDelay)
                }
                guard !Task.isCancelled else { return }
            }
            networkSince = networkReturns
            nasSince = nasReturns
            SynologyDiagnostics.metadataSync.info("Sync pass started retry=\(retry, privacy: .public)")
            let complete = await pass(includeSharedSpace: includeSharedSpace)
            SynologyDiagnostics.metadataSync.info("Sync pass ended complete=\(complete, privacy: .public) collections=\(self.collections.count, privacy: .public) unavailable=\(self.unavailableCollections.count, privacy: .public)")
            if complete { break }
            guard !Task.isCancelled else { return }
            // What failed while the NAS was away is read again at once.
            reconnected = nasReturns != nasSince
            retry = true
        }
        guard !Task.isCancelled else { return }
        endActivity()
        progress.running = false
        progress.currentTitle = nil
        progress.nextRetry = nil
    }

    /// Waits for the delay, or less when another collection is shown, or when the network path
    /// returned or the NAS answered again since the counts given, which are taken when the
    /// pass started. Collections requeued meanwhile load at once; one that stays incomplete
    /// waits for the next pass.
    private func waitForRetry(_ delay: Duration, networkSince: Int, nasSince: Int) async {
        let changes = focusChanges
        let deadline = ContinuousClock.now + delay
        while !Task.isCancelled, ContinuousClock.now < deadline, networkReturns == networkSince,
              nasReturns == nasSince, focusChanges == changes {
            if !pending.isEmpty, let repository = library?.repository {
                let retry = progress.nextRetry
                _ = await drainRequeued(repository)
                guard !Task.isCancelled else { return }
                progress.nextRetry = retry
                continue
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Loads the requeued collections outside a pass; the Activity entry shows only them.
    /// Returns whether every one was verified.
    private func drainRequeued(_ repository: CachedPhotosRepository) async -> Bool {
        guard let library else { return true }
        drainScope = Set(pending.map(\.collection))
        progress.running = true
        progress.nextRetry = nil
        progress.currentTitle = nil
        beginActivity(library.activity)
        let (signals, signal) = AsyncStream.makeStream(of: Void.self)
        // Nothing else is discovered: the loop ends once the queue is empty.
        signal.finish()
        let complete = await drain(repository, wakeups: signals)
        guard !Task.isCancelled else { return false }
        SynologyDiagnostics.metadataSync.info("Sync requeued collections loaded complete=\(complete, privacy: .public)")
        drainScope = nil
        endActivity()
        progress.running = false
        progress.currentTitle = nil
        return complete
    }

    /// One pass: discovery queues each target as soon as its timeline is known, while the
    /// loading loop reads the shown collection and the queued targets in order. Pages
    /// verified earlier this run finish from the cache without a request. Returns whether
    /// every target was discovered and fully verified.
    private func pass(includeSharedSpace: Bool) async -> Bool {
        guard let library, let repository = library.repository else { return true }
        progress.running = true
        progress.nextRetry = nil
        progress.currentTitle = nil
        progress.discovery = Discovery()
        beginActivity(library.activity)
        unavailableCollections = []
        pending = []
        baseTargets = []
        let (signals, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        pendingSignal = signal
        defer { pendingSignal = nil }
        async let discovered = discover(repository: repository, includeSharedSpace: includeSharedSpace, signal: signal)
        let complete = await drain(repository, wakeups: signals)
        let discoveryComplete = await discovered
        return complete && discoveryComplete && !Task.isCancelled
    }

    /// The loading loop: reads the shown collection and the queued targets in order until
    /// `wakeups` has finished and nothing is queued. Returns whether every target was verified.
    private func drain(_ repository: CachedPhotosRepository, wakeups: AsyncStream<Void>) async -> Bool {
        var complete = true
        var wakeups = wakeups.makeAsyncIterator()
        while !Task.isCancelled {
            await waitUntilReachable()
            switch await runFocusIfNeeded(repository) {
            case .incomplete: complete = false
            case .paused: continue
            default: break
            }
            guard !pending.isEmpty else {
                // Ends once the signal has finished and every queued target was taken.
                if await wakeups.next(isolation: #isolation) == nil, pending.isEmpty { break }
                continue
            }
            let target = pending.removeFirst()
            guard !verifiedCollections.contains(target.collection) else { continue }
            switch await load(target, repository: repository) {
            case .verified: break
            case .incomplete: complete = false
            case .preempted, .paused:
                // A requeue has already queued the collection with its newer timeline.
                if !pending.contains(where: { $0.collection == target.collection }) { pending.insert(target, at: 0) }
            case .cancelled: return false
            }
        }
        return complete && !Task.isCancelled
    }

    /// Finds the library targets, owned albums and each space's folder tree, queueing every
    /// target as soon as its timeline is known. Returns whether every collection was resolved.
    private func discover(repository: CachedPhotosRepository, includeSharedSpace: Bool,
                          signal: AsyncStream<Void>.Continuation) async -> Bool {
        defer {
            signal.finish()
            if !Task.isCancelled {
                progress.discovery.running = false
                publishProgress(force: true)
            }
        }
        guard let library else { return false }
        let discovery = await library.discoverTimelineWarmingTargets(includeSharedSpace: includeSharedSpace) { event in
            switch event {
            case .listed(let count):
                progress.discovery.known += count
            case .resolved(let target):
                progress.discovery.checked += 1
                if let target {
                    baseTargets.append(target)
                    enqueue(Target(collection: target.collection, snapshot: target.snapshot, title: target.title), signal: signal)
                }
            }
            publishProgress()
        }
        guard !Task.isCancelled else { return false }
        let foldersComplete = await discoverFolders(repository, includeSharedSpace: includeSharedSpace, signal: signal)
        return discovery.failures.isEmpty && foldersComplete && !Task.isCancelled
    }

    private func enqueue(_ target: Target, signal: AsyncStream<Void>.Continuation) {
        if collections[target.collection] == nil {
            collections[target.collection] = CollectionProgress(total: target.snapshot.sections.count)
        }
        pending.append(target)
        signal.yield()
    }

    /// One folder read during discovery: its listing and, unless verified earlier this run, its timeline.
    private struct FolderRequest: Sendable {
        let id: Int64
        let space: PhotoSpace
        let known: FolderSummary?
    }

    private struct FolderVisit: Sendable {
        enum Timeline: Sendable { case skipped, failed, loaded(TimelineSnapshot) }
        let request: FolderRequest
        var space: PhotoSpace { request.space }
        var directory: FolderDirectory?
        var directoryVerified = false
        /// The NAS refused the Shared Space listing with API error 801: settled, not failed.
        var denied = false
        var timeline = Timeline.skipped

        var failed: Bool {
            guard directory != nil else { return !denied }
            if case .failed = timeline { return true }
            return false
        }
    }

    /// Walks the folder tree of each space breadth-first, reading several folders at once,
    /// and queues the non-empty folders not yet verified this run. A child carries its
    /// summary from the parent's listing when that listing was verified this run. Returns
    /// whether every folder was read. A folder that failed while the NAS could not be reached
    /// is read again once it answers.
    private func discoverFolders(_ repository: CachedPhotosRepository, includeSharedSpace: Bool,
                                 signal: AsyncStream<Void>.Continuation) async -> Bool {
        var complete = true
        var queue = [FolderRequest(id: 0, space: .personal, known: nil)]
            + (includeSharedSpace ? [FolderRequest(id: 0, space: .shared, known: nil)] : [])
        progress.discovery.known += queue.count
        await withTaskGroup(of: FolderVisit.self) { group in
            var running = 0
            while !Task.isCancelled {
                if !nasReachable, running == 0, !queue.isEmpty {
                    await waitUntilReachable()
                    continue
                }
                while nasReachable, running < LibraryModel.warmingDiscoveryConcurrency, !queue.isEmpty {
                    let next = queue.removeFirst()
                    let verified = verifiedCollections
                    group.addTask {
                        await Self.visitFolder(repository, next, skipping: verified)
                    }
                    running += 1
                }
                guard let visit = await group.next() else { break }
                running -= 1
                if visit.failed, await nasIsUnreachable(repository) {
                    queue.insert(visit.request, at: 0)
                    continue
                }
                progress.discovery.checked += 1
                defer { publishProgress() }
                guard let directory = visit.directory else { if !visit.denied { complete = false }; continue }
                if visit.directoryVerified { library?.noteUnreadableFolderDetails(in: directory, space: visit.space) }
                queue += directory.children.map { FolderRequest(id: $0.id, space: visit.space, known: visit.directoryVerified ? $0 : nil) }
                progress.discovery.known += directory.children.count
                let collection = PhotoCollectionDescriptor.folder(directory.folder.id, space: visit.space)
                switch visit.timeline {
                case .skipped: continue
                case .failed: complete = false
                case .loaded(let snapshot):
                    guard !snapshot.sections.isEmpty else { verifiedCollections.insert(collection); continue }
                    let title = visit.space == .shared ? "Shared folder \(directory.folder.name)" : "Folder \(directory.folder.name)"
                    enqueue(Target(collection: collection, snapshot: snapshot, title: title), signal: signal)
                }
            }
            group.cancelAll()
        }
        return complete
    }

    nonisolated private static func visitFolder(_ repository: CachedPhotosRepository, _ request: FolderRequest,
                                                skipping verified: Set<PhotoCollectionDescriptor>) async -> FolderVisit {
        var visit = FolderVisit(request: request)
        let space = request.space
        let (latest, denied) = await folderDirectory(repository, id: request.id, space: space, known: request.known)
        guard let (directory, directoryVerified) = latest else {
            visit.denied = denied
            return visit
        }
        visit.directory = directory
        visit.directoryVerified = directoryVerified
        let collection = PhotoCollectionDescriptor.folder(directory.folder.id, space: space)
        guard !verified.contains(collection) else { return visit }
        visit.timeline = await verifiedSnapshot(repository, collection: collection).map { .loaded($0) } ?? .failed
        return visit
    }

    /// Loads the shown collection first when it still needs work.
    private func runFocusIfNeeded(_ repository: CachedPhotosRepository) async -> Outcome? {
        guard let focus, !verifiedCollections.contains(focus), !unavailableCollections.contains(focus) else { return nil }
        loadingCollection = focus
        loadingIsStale = false
        defer { loadingCollection = nil }
        guard let snapshot = await Self.verifiedSnapshot(repository, collection: focus) else {
            if await nasIsUnreachable(repository) { return .paused }
            unavailableCollections.insert(focus)
            return .incomplete
        }
        guard focus == self.focus else { return nil }
        // Requeued while its timeline was read: the next round reads the newer one.
        if loadingIsStale { return .preempted }
        drainScope?.insert(focus)
        if snapshot.sections.isEmpty { verifiedCollections.insert(focus); return .verified }
        if collections[focus] == nil { collections[focus] = CollectionProgress(total: snapshot.sections.count) }
        let title = "Current collection"
        return await load(Target(collection: focus, snapshot: snapshot, title: title), repository: repository)
    }

    private func load(_ target: Target, repository: CachedPhotosRepository) async -> Outcome {
        let loader = TimelineSectionCacheLoader(repository: repository, collection: target.collection, snapshot: target.snapshot)
        loaders.append(loader)
        loadingCollection = target.collection
        loadingIsStale = false
        defer {
            loadingCollection = nil
            loaders.removeAll { $0 === loader }
            Task { await loader.shutdown() }
        }
        let stream = await loader.observe()
        await loader.loadUnverified()
        var last: TimelineSectionCacheProgress?
        var sawRunning = false
        for await value in stream {
            guard !Task.isCancelled else { return .cancelled }
            // Requeued with a newer timeline, whose progress replaced this one's.
            if loadingIsStale { await loader.cancel(); return .preempted }
            last = value
            collections[target.collection] = CollectionProgress(total: value.total, verified: value.verified,
                                                                failed: value.failed, state: .running)
            progress.currentTitle = target.title
            publishProgress()
            if !nasReachable {
                await loader.cancel()
                collections[target.collection]?.state = .queued
                return .paused
            }
            if value.state == .running { sawRunning = true }
            if sawRunning ? value.state != .running : value.state == .finished { break }
            if let focus, focus != target.collection, !verifiedCollections.contains(focus), !unavailableCollections.contains(focus) {
                await loader.cancel()
                collections[target.collection]?.state = .queued
                return .preempted
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        if loadingIsStale { return .preempted }
        if last.map({ $0.verified != $0.total }) ?? true, await nasIsUnreachable(repository) {
            collections[target.collection]?.state = .queued
            return .paused
        }
        guard !loadingIsStale else { return .preempted }
        collections[target.collection]?.state = .done
        publishProgress()
        SynologyDiagnostics.metadataSync.debug("Sync loaded collection=\(target.collection.rawValue, privacy: .public) verified=\(last?.verified ?? 0, privacy: .public) failed=\(last?.failed ?? 0, privacy: .public) total=\(last?.total ?? 0, privacy: .public)")
        if let last, last.verified == last.total {
            verifiedCollections.insert(target.collection)
            return .verified
        }
        unavailableCollections.insert(target.collection)
        return .incomplete
    }

    nonisolated private static func verifiedSnapshot(_ repository: CachedPhotosRepository, collection: PhotoCollectionDescriptor) async -> TimelineSnapshot? {
        for await event in await repository.timeline(collection: collection) {
            if Task.isCancelled { return nil }
            if case .value(let snapshot, true) = event { return snapshot }
        }
        return nil
    }

    /// The last listing read, and whether the NAS refused a Shared Space listing with API error 801.
    nonisolated private static func folderDirectory(_ repository: CachedPhotosRepository, id: Int64, space: PhotoSpace,
                                                    known: FolderSummary?) async -> ((FolderDirectory, verified: Bool)?, denied: Bool) {
        var latest: (FolderDirectory, verified: Bool)?
        var denied = false
        for await event in await repository.folderDirectory(id: id, space: space, known: known) {
            if Task.isCancelled { return (nil, false) }
            switch event {
            case .value(let directory, let verified): latest = (directory, verified)
            case .failure(let error): denied = space == .shared && error == .server(.api(801))
            }
        }
        return (latest, denied)
    }

    private func publishProgress(force: Bool = false) {
        // A stopped pass must not overwrite the reset progress.
        guard !Task.isCancelled else { return }
        recountProgress()
        progress.running = true
        updateActivityStatus(force: force)
    }

    private func recountProgress() {
        let values = collections.values
        progress.total = values.reduce(0) { $0 + $1.total }
        progress.verified = values.reduce(0) { $0 + $1.verified }
        progress.failed = values.reduce(0) { $0 + $1.failed }
    }

    private func beginActivity(_ center: ActivityCenter) {
        guard activityHandle == nil else { return }
        activityHandle = center.begin(.metadataSync)
        lastActivityStatus = nil
        updateActivityStatus(force: true)
    }

    /// At most once a second, so per-page progress does not re-render the Activity panel and toolbar.
    /// In a pass, one bar follows discovery, the other the sections loaded of those found so far;
    /// requeued collections loaded outside a pass show only their own sections.
    private func updateActivityStatus(force: Bool = false) {
        guard let activityHandle else { return }
        let now = ContinuousClock.now
        if !force, let lastActivityStatus, now - lastActivityStatus < Self.activityStatusInterval { return }
        lastActivityStatus = now
        activityHandle.status(progress.paused ? Self.pausedStatus : nil)
        let scoped = drainScope.map { $0.compactMap { collections[$0] } } ?? Array(collections.values)
        let total = scoped.reduce(0) { $0 + $1.total }
        let verified = scoped.reduce(0) { $0 + $1.verified }
        let fraction = total > 0 ? Double(verified) / Double(total) : nil
        let sections = total > 0 ? "\(verified) of \(total) sections" : "Waiting for collections"
        let loadStage = ActivityStage(title: [progress.currentTitle, sections].compactMap { $0 }.joined(separator: " · "),
                                      fraction: fraction)
        activityHandle.progress(fraction: fraction)
        guard drainScope == nil else { activityHandle.stages([loadStage]); return }
        let discovery = progress.discovery
        let discoveryStage: ActivityStage
        if discovery.running {
            discoveryStage = ActivityStage(
                title: discovery.known > 0 ? "Discovering collections · \(discovery.checked) of \(discovery.known)" : "Discovering collections",
                fraction: discovery.known > 0 ? Double(discovery.checked) / Double(discovery.known) : nil)
        } else {
            discoveryStage = ActivityStage(title: "Discovered \(discovery.known) collection\(discovery.known == 1 ? "" : "s")", fraction: 1)
        }
        activityHandle.stages([discoveryStage, loadStage])
    }

    private func endActivity() {
        activityHandle?.discard()
        activityHandle = nil
    }
}

extension EnvironmentValues {
    /// The sync model without observing it. Views that only call its methods or pass it on
    /// read this instead of `@EnvironmentObject`, so its frequent progress updates do not
    /// re-render them.
    @Entry var metadataSyncModel: MetadataSyncModel?
}
