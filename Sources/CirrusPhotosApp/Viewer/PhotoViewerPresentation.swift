import AppKit
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

@MainActor
final class PhotoViewerPresentation: ObservableObject {
    @Published private(set) var state: PhotoViewerState? { didSet { noteOriginalFailure(); updateStatus() } }
    @Published private(set) var image: NSImage?
    @Published private(set) var decodeFailure: String? { didSet { updateStatus() } }
    @Published private(set) var isDecodingFullImage = false { didSet { updateStatus() } }
    @Published private(set) var invalidationMessage: String? { didSet { updateStatus() } }
    @Published private(set) var isClosing = false
    @Published private(set) var rotationPending = false
    @Published private(set) var isDisplayingFullResolution = false
    @Published var zoom: Double = 1

    private(set) var session: PhotoViewerSession
    let source: PhotoViewerSourceAnchor
    let originalItemID: Int64
    private(set) var snapshotRevision: Int
    /// The registration of the shown filter or stacked view that the viewer last caught up with.
    var registrationRevision = 0
    /// The library index is being rebuilt; the photo stays on screen and navigation waits for it.
    @Published private(set) var isAwaitingIndex = false
    /// A move the session has not shown yet, with the generation of its state once known.
    private var move: (id: UUID, delta: Int, generation: UInt64?)?
    /// Commands given during a move, in order. They run once it is shown, so each applies to the
    /// photo it was given for.
    private var waitingCommands: [() -> Void] = []
    private var isRunningWaitingCommand = false
    let canvasController = PhotoViewerCanvasController()
    /// The short status, hover text and progress line state, kept apart so progress updates
    /// don't redraw the whole viewer.
    let statusModel = ViewerStatusModel()
    var onInfoItemChanged: ((PhotoItem?) -> Void)?
    private let initialItem: PhotoItem
    /// The last photo shown, where a relocated viewer continues while the next one still loads.
    private var lastItem: PhotoItem?
    private(set) var index: LibraryIndex
    let repository: CachedPhotosRepository
    /// The shown collection; `relocate` follows a filter or stacked view that was replaced.
    private(set) var collection: PhotoCollectionDescriptor
    let isIncoming: Bool
    /// Where favorite and rotation changes report progress and failures.
    let activity: ActivityCenter
    private let videoQuality: VideoQualityPreference
    private let thumbnailSize: ThumbnailSize
    private let imageQuality: ViewerImageQuality
    private let rawImageQuality: ViewerImageQuality
    private var filmstripEnabled = false
    /// The size of the image on screen.
    private(set) var displayedTier: ViewerImageTier? { didSet { updateStatus() } }
    private var transfer: TransferProgress? { didSet { updateStatus() } }
    private var transferStalled = false { didSet { updateStatus() } }
    /// Full-resolution bytes arrived from the NAS for the current item.
    private var networkLoaded = false { didSet { updateStatus() } }
    private var videoPlayback: VideoPlaybackStatus? { didSet { updateStatus() } }
    private var transferResource: FullImageResource?
    private var transferTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var lastTransferActivity = ContinuousClock.now

    /// The app is signing in to the NAS, which every network load waits for.
    @Published private(set) var isSigningIn = false { didSet { updateStatus() } }
    private var signInTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    /// The current item's last original failure, kept while the original is retried so its
    /// problem line does not blink with each attempt.
    private var originalFailure: (generation: UInt64, message: String)?
    private var decodeTask: Task<Void, Never>?
    private var thumbnailDecodeTask: Task<Void, Never>?
    private var neighborDecodeTasks: [String: Task<Void, Never>] = [:]
    private var neighborPreviewTasks: [String: Task<Void, Never>] = [:]
    @Published private var decodedNeighborPreviews: [String: NSImage] = [:]
    private var neighborPreviewData: [String: Data] = [:]
    @Published private(set) var decodedThumbnails: [String: NSImage] = [:]
    private var currentGeneration: UInt64?
    private var lastThumbnailData: Data?
    private var lastFullData: Data?
    private var hasDisplayedFullImage = false
    private var adoptedNeighborPreview = false
    private var lastFullImageFailureItemID: Int64?

    init(repository: CachedPhotosRepository, collection: PhotoCollectionDescriptor,
         index: LibraryIndex, request: PhotoViewerOpenRequest,
         thumbnailSize: ThumbnailSize, imageQuality: ViewerImageQuality = .original,
         rawImageQuality: ViewerImageQuality = .large,
         videoQuality: VideoQualityPreference = .automatic,
         isIncoming: Bool = false, activity: ActivityCenter = ActivityCenter(),
         allowNetwork: Bool, snapshotRevision: Int) {
        self.activity = activity
        source = request.source
        originalItemID = request.seed.item.id
        initialItem = request.seed.item
        self.index = index
        self.repository = repository
        self.collection = collection
        self.videoQuality = videoQuality
        self.thumbnailSize = thumbnailSize
        self.imageQuality = imageQuality
        self.rawImageQuality = rawImageQuality
        self.isIncoming = isIncoming
        self.snapshotRevision = snapshotRevision
        image = request.source.image
        displayedTier = request.source.image == nil ? nil : .thumbnail(thumbnailSize)
        session = PhotoViewerSession(repository: repository, collection: collection,
                                     index: index, seed: request.seed,
                                     thumbnailSize: thumbnailSize,
                                     imageQuality: imageQuality,
                                     rawImageQuality: rawImageQuality,
                                     videoQuality: videoQuality,
                                     allowNetwork: allowNetwork,
                                     maximumPages: 3)
        observeSession()
        signInTask = Task { [weak self] in
            for await status in await repository.authentication() {
                guard !Task.isCancelled, let self else { return }
                let signingIn = status == .loggingIn
                guard self.isSigningIn != signingIn else { continue }
                // Waiting for the sign-in is not a stall; the load only starts after it.
                self.lastTransferActivity = .now
                if self.transferStalled { self.transferStalled = false }
                self.isSigningIn = signingIn
            }
        }
    }

    private func observeSession() {
        let session = session
        stateTask?.cancel()
        stateTask = Task { [weak self] in
            for await next in await session.states() {
                guard !Task.isCancelled else { return }
                self?.receive(next)
            }
        }
    }

    deinit {
        signInTask?.cancel()
        stateTask?.cancel()
        decodeTask?.cancel()
        thumbnailDecodeTask?.cancel()
        for task in neighborDecodeTasks.values { task.cancel() }
        for task in neighborPreviewTasks.values { task.cancel() }
        transferTask?.cancel()
        stallTask?.cancel()
        let session = session
        Task { await session.close() }
    }

    var filename: String {
        if let state { return state.item?.filename ?? "Loading photo…" }
        return initialItem.filename ?? "Untitled"
    }

    /// The capture date shown before the status in the toolbar title.
    var dateText: String {
        let time: Int64? = state == nil ? initialItem.time : state?.item?.time
        return time.map { Self.dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval($0))) } ?? ""
    }

    private func updateStatus() {
        statusModel.update(currentStatus(), generation: state?.selection.generation)
    }

    private func currentStatus() -> ViewerStatus {
        if let invalidationMessage { return .message(invalidationMessage) }
        guard let state else { return .opening }
        if state.item == nil {
            if case .failure(let message) = state.metadataStatus { return .message(message) }
            return .opening
        }
        return ViewerStatus.make(ViewerStatus.Inputs(
            displayed: displayedTier, fullStatus: state.fullImageStatus,
            isLoadingLargePreview: state.isLoadingLargePreview, largePreviews: loadsLargePreviews(for: state.item),
            isDecoding: isDecodingFullImage, decodeFailure: decodeFailure,
            transfer: transfer, networkLoaded: networkLoaded, stalled: transferStalled,
            allowNetwork: state.allowNetwork, isSigningIn: isSigningIn,
            video: state.videoResource.map {
                ViewerStatus.Video(variant: $0.variant, preference: videoQuality, playback: videoPlayback)
            }, isUnresolvedVideo: state.item?.isVideo == true && state.videoResource == nil,
            fullImageLimit: state.fullImageLimit, isRAW: state.item?.isRAW == true))
    }

    /// Large previews load before originals, so they share the progress bar.
    private func loadsLargePreviews(for item: PhotoItem?) -> Bool {
        let quality = item?.isRAW == true ? rawImageQuality : imageQuality
        return quality == .largeThenOriginal && thumbnailSize != .xl
    }

    /// The final still is on screen: full resolution, or the large preview where the original is not shown.
    var isDisplayingBestStill: Bool {
        isDisplayingFullResolution || (state?.fullImageLimit != nil && displayedTier == .thumbnail(.xl))
    }

    var decodedThumbnailIdentities: Set<String> { Set(decodedThumbnails.keys) }

    var previousNeighborImage: NSImage? { neighborImage(state?.previousNeighbor) }
    var nextNeighborImage: NSImage? { neighborImage(state?.nextNeighbor) }
    var previousNeighborItemID: Int64? { state?.previousNeighbor?.itemID }
    var nextNeighborItemID: Int64? { state?.nextNeighbor?.itemID }
    var previousNeighborIsLivePhoto: Bool { state?.previousNeighbor?.isLivePhoto == true }
    var nextNeighborIsLivePhoto: Bool { state?.nextNeighbor?.isLivePhoto == true }

    private func neighborImage(_ neighbor: PhotoViewerNeighbor?) -> NSImage? {
        guard let identity = neighbor?.thumbnailIdentity else { return nil }
        return decodedNeighborPreviews[identity] ?? decodedThumbnails[identity]
    }

    var canRetry: Bool {
        invalidationMessage == nil && state != nil && decodeFailure != nil
    }

    /// Why the current video cannot play, once that is known.
    var unavailableVideoMessage: String? {
        guard state?.item?.isVideo == true, state?.videoResource == nil,
              case .unsupported(let message) = state?.fullImageStatus else { return nil }
        return message
    }

    var canToggleFavorite: Bool {
        !isIncoming && invalidationMessage == nil && !isAwaitingIndex && !isClosing && state?.item != nil &&
            state?.metadataVerified == true && state?.allowNetwork == true &&
            state?.favoriteUpdating == false
    }

    func toggleFavorite() {
        guard canToggleFavorite, let item = state?.item, let state,
              index.sections.indices.contains(state.desiredLocation.sectionIndex) else { return }
        let section = index.sections[state.desiredLocation.sectionIndex]
        let collection = collection, repository = repository
        Task {
            // In a stacked view the stack's hidden files share the favorite state: a stack that is
            // not entirely favorited becomes favorited.
            let members = await stackMembers(of: item)
            let files = [item] + (members ?? [])
            let target = !files.allSatisfy(\.isFavorite)
            let affected = files.filter { $0.isFavorite != target }
            let action = SelectionFavoriteAction(affectedIDs: affected.map(\.id), targetFavorite: target,
                                                 sectionsByID: [item.id: section], collection: collection,
                                                 itemsByID: Dictionary(uniqueKeysWithValues: affected.map { ($0.id, $0) }))
            let items = affected.map { ActivityItem(photo: $0, collection: collection) }
            // A retry sends exactly these files, so an unverified stack offers none.
            let handle = activity.begin(.favorite(target), items: items, retry: members == nil ? nil :
                                            FavoriteActivity.retry(action, repository: repository, activity: activity))
            guard members != nil else {
                handle.fail(Self.unverifiedStack, operation: "Viewer favorite")
                return
            }
            var hiddenIDs = Set(affected.map(\.id)).subtracting([item.id])
            if item.isFavorite != target {
                switch await session.toggleFavorite(expecting: item.id) {
                case nil:
                    let now = await session.state()
                    guard now.isClosed || now.item?.id != item.id else { handle.discard(); return }
                    // The viewer moved on before the write, so the photo is changed with its stack.
                    hiddenIDs.insert(item.id)
                case .failure(let error): handle.fail(error, operation: "Viewer favorite"); return
                case .success: break
                }
            }
            guard !hiddenIDs.isEmpty else { handle.succeed(); return }
            do {
                try await repository.setFavoritesBatch(action: action.restricted(to: hiddenIDs))
                handle.succeed()
            } catch {
                // A shown file is already changed, so only these can have failed.
                let batch = error as? BatchFavoriteError
                let failed = batch.map { Set($0.outcome.failedIDs) } ?? hiddenIDs
                handle.fail(batch?.underlyingError ?? error, operation: "Viewer favorite",
                            failedItems: items.filter { $0.photoID.map(failed.contains) ?? false })
            }
        }
    }

    private static let unverifiedStack = RepositoryError.stale("The photo's stack could not be verified. Try again.")

    /// The displayed item's hidden stack members: empty outside a stacked view, nil when they
    /// cannot be verified.
    private func stackMembers(of item: PhotoItem) async -> [PhotoItem]? {
        await StackMemberResolver(repository: repository).membersToChange(with: item.id, in: collection)
    }

    var canRotate: Bool {
        !isIncoming && invalidationMessage == nil && !isAwaitingIndex && !isClosing && !rotationPending &&
            state?.metadataVerified == true && state?.allowNetwork == true &&
            state?.item?.hasDisplayableStillImage == true
    }

    var canAnnotate: Bool {
        !isIncoming && invalidationMessage == nil && !isAwaitingIndex && !isClosing && state?.item != nil &&
            state?.metadataVerified == true && state?.allowNetwork == true
    }

    /// The timeline an action on the displayed item must still match. Favorites and filtered or stacked
    /// viewers keep their opening index while favorites change, the filter's scan adds days or an edited
    /// photo leaves the filter, so their timeline is not compared.
    private var expectedTimelineFingerprint: String? {
        collection.favoriteOnly || collection.isLibraryFilter ? nil : index.fingerprint
    }

    /// The item displayed now, with its stack's hidden files, as a rating or tag target. The edit may
    /// run later, so it keeps this item when the viewer shows another one or closes meanwhile.
    func annotationResolver() -> LibraryModel.AnnotationResolver {
        guard canAnnotate, let item = state?.item else { return { nil } }
        let repository = repository, collection = collection, fingerprint = expectedTimelineFingerprint
        return {
            guard let members = await StackMemberResolver(repository: repository).membersToChange(with: item.id, in: collection) else { return nil }
            let files = [item] + members
            return SelectionAnnotationAction(itemIDs: files.map(\.id), collection: collection,
                                             itemsByID: Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) }),
                                             expectedTimelineFingerprint: fingerprint)
        }
    }

    /// The displayed item alone, as thumbnail rotation and repair use it.
    func rotationAction() -> SelectionRotationAction? {
        guard canRotate, let state, let item = state.item,
              index.sections.indices.contains(state.desiredLocation.sectionIndex) else { return nil }
        let section = index.sections[state.desiredLocation.sectionIndex]
        return SelectionRotationAction(itemIDs: [item.id], sectionsByID: [item.id: section],
                                       collection: collection, itemsByID: [item.id: item],
                                       expectedTimelineFingerprint: expectedTimelineFingerprint)
    }

    func rotate(_ direction: PhotoRotationDirection) {
        afterMove { [weak self] in self?.rotateShownPhoto(direction) }
    }

    private func rotateShownPhoto(_ direction: PhotoRotationDirection) {
        guard let shownAction = rotationAction(), let item = state?.item else { return }
        rotationPending = true
        let priorImage = image
        let repository = repository
        let turnedImage = image.map { Self.rotatedImage($0, direction: direction) }
        image = turnedImage
        let handle = activity.begin(.rotate(direction), items: shownAction.activityItems(direction))
        Task { [weak self] in
            do {
                // In a stacked view, the stack's hidden files turn to match.
                guard let members = await self?.stackMembers(of: item) else { throw Self.unverifiedStack }
                let rotatable = members.filter { $0.hasDisplayableStillImage && $0.additional?.thumbnail != nil }
                let action = SelectionRotationAction(
                    itemIDs: shownAction.itemIDs, sectionsByID: shownAction.sectionsByID, collection: shownAction.collection,
                    itemsByID: shownAction.itemsByID, expectedTimelineFingerprint: shownAction.expectedTimelineFingerprint,
                    stackMembersByID: rotatable.isEmpty ? [:] : [item.id: rotatable])
                handle.setItems(action.activityItems(direction))
                try await repository.rotate(action, direction: direction)
                handle.succeed()
            } catch {
                // Another photo or a newer rendition may have replaced the turned image.
                if let self, self.image === turnedImage { self.image = priorImage }
                handle.fail(error, operation: "Viewer rotation")
            }
            self?.rotationPending = false
        }
    }

    func sectionOffsetHint(for location: PhotoViewerLocation) -> Int? {
        guard index.sections.indices.contains(location.sectionIndex) else { return nil }
        return index.sections[location.sectionIndex].offset
    }

    /// Problems with the current item; for videos only those the NAS's metadata reports.
    var problems: [String] {
        guard invalidationMessage == nil, let state, let item = state.item else { return [] }
        return ViewerProblems.make(ViewerProblems.Inputs(
            filesize: item.filesize, thumbnail: item.additional?.thumbnail,
            thumbnailStatus: state.thumbnailStatus, fullStatus: shownFullStatus(state),
            fullImageLimit: state.fullImageLimit, decodeFailure: decodeFailure,
            hasImage: image != nil, allowNetwork: state.allowNetwork, isVideo: item.isVideo))
    }

    private func noteOriginalFailure() {
        guard let state else { originalFailure = nil; return }
        let generation = state.selection.generation
        switch state.fullImageStatus {
        case .failure(let message): originalFailure = (generation, message)
        case .loading where originalFailure?.generation == generation: break
        default: originalFailure = nil
        }
    }

    private func shownFullStatus(_ state: PhotoViewerState) -> PhotoViewerResourceStatus {
        if state.fullImageStatus == .loading, let originalFailure,
           originalFailure.generation == state.selection.generation {
            return .failure(originalFailure.message)
        }
        return state.fullImageStatus
    }

    /// With no image shown, nothing more is coming: the viewer stops showing progress.
    var hasFinishedWithoutImage: Bool {
        guard image == nil, let state else { return false }
        if decodeFailure != nil { return true }
        if state.item == nil, case .failure = state.metadataStatus { return true }
        switch state.thumbnailStatus {
        case .failure, .unsupported: break
        default: return false
        }
        if state.fullImageLimit == .qualitySetting { return true }
        switch state.fullImageStatus {
        case .failure, .unsupported, .idle: return true
        case .loading, .ready: return false
        }
    }

    /// Why the viewer has no item to show, when its metadata failed.
    var metadataFailure: String? {
        guard let state, state.item == nil, case .failure(let message) = state.metadataStatus else { return nil }
        return message
    }

    func setFilmstripEnabled(_ enabled: Bool) {
        filmstripEnabled = enabled
        let session = session
        Task { await session.setFilmstripEnabled(enabled) }
    }

    func navigateToOrdinal(_ ordinal: Int) {
        afterMove { [weak self] in
            guard let self, let current = state?.desiredLocation.ordinal else { return }
            startMove(by: ordinal - current)
        }
    }

    func navigatePrevious() { afterMove { [weak self] in self?.startMove(by: -1) } }

    func navigateNext() { afterMove { [weak self] in self?.startMove(by: 1) } }

    /// Whether the photo in `state` is about to be replaced by the one moved to.
    var isMoving: Bool { move != nil }

    /// Runs a command on the photo moved to: now, or once a move under way is shown.
    func afterMove(_ command: @escaping () -> Void) {
        if move == nil, waitingCommands.isEmpty || isRunningWaitingCommand { command() } else { waitingCommands.append(command) }
    }

    private func startMove(by delta: Int) {
        guard invalidationMessage == nil, !isAwaitingIndex, !isClosing else { return }
        let id = UUID(), session = session
        move = (id, delta, nil)
        Task { [weak self] in
            let generation = await session.navigate(by: delta)
            guard let self, move?.id == id else { return }
            move?.generation = generation
            finishShownMove()
        }
    }

    private func finishShownMove() {
        guard let generation = move?.generation, let state, state.selection.generation >= generation else { return }
        move = nil
        runWaitingCommands()
    }

    private func runWaitingCommands() {
        while move == nil, !isRunningWaitingCommand, !waitingCommands.isEmpty {
            let command = waitingCommands.removeFirst()
            isRunningWaitingCommand = true
            command()
            isRunningWaitingCommand = false
        }
    }

    /// The viewer ended during a move: waiting commands run now and find that they cannot apply.
    private func abandonMove() {
        move = nil
        runWaitingCommands()
    }

    func updateAllowNetwork(_ allow: Bool) { Task { await session.updateAllowNetwork(allow) } }

    func retry() {
        guard !isClosing else { return }
        decodeFailure = nil
        lastFullData = nil
        Task { await session.retry() }
    }

    /// Keeps the photo on screen until `relocate` receives the rebuilt index.
    func awaitNewIndex() {
        guard invalidationMessage == nil, !isClosing else { return }
        isAwaitingIndex = true
    }

    /// Continues in a rebuilt index: a new session starts at the same item, or the nearest one
    /// when it is gone, and keeps the images already on screen. Closes when the index is empty.
    /// `replacement` is the collection now shown in place of the viewer's filter or stacked view.
    func relocate(in newIndex: LibraryIndex, of replacement: PhotoCollectionDescriptor? = nil, source: PhotoCollectionDescriptor, snapshotRevision revision: Int, allowNetwork: Bool) {
        guard invalidationMessage == nil, !isClosing else { return }
        let item = state?.item ?? lastItem ?? initialItem
        let location = state?.desiredLocation
            ?? PhotoViewerLocation(sectionIndex: 0, pageOffset: 0, ordinal: 0)
        guard let seed = PhotoViewerSeed.relocated(item, at: location, in: source, from: index, to: newIndex) else {
            invalidateForNewIndex("No photos left here.")
            return
        }
        isAwaitingIndex = false
        index = newIndex
        if let replacement { collection = replacement }
        snapshotRevision = revision
        let previous = session
        Task { await previous.close() }
        session = PhotoViewerSession(repository: repository, collection: collection, index: newIndex, seed: seed,
                                     thumbnailSize: thumbnailSize, imageQuality: imageQuality,
                                     rawImageQuality: rawImageQuality,
                                     videoQuality: videoQuality, allowNetwork: allowNetwork, maximumPages: 3,
                                     relocatedFrom: state?.selection.generation ?? 1)
        if filmstripEnabled {
            let session = session
            Task { await session.setFilmstripEnabled(true) }
        }
        observeSession()
        // The replaced session took the move with it.
        if let move { startMove(by: move.delta) }
    }

    /// Reads a photo that is not verified again after its filter or stacked view registered again, which
    /// is when its source page was verified. A verified photo keeps its index, so its loads continue.
    func catchUp(with snapshot: TimelineSnapshot, source: PhotoCollectionDescriptor, registrationRevision revision: Int) {
        guard collection.isLibraryFilter, registrationRevision != revision, invalidationMessage == nil,
              !isAwaitingIndex, !isClosing, let state, !state.metadataVerified else { return }
        registrationRevision = revision
        if state.item == nil {
            retry()
        } else {
            relocate(in: LibraryIndex(snapshot: snapshot), source: source, snapshotRevision: snapshotRevision,
                     allowNetwork: state.allowNetwork)
        }
    }

    /// Stops the viewer with a message, for a collection that is no longer shown.
    func invalidateForNewIndex(_ message: String = "Library changed. Return to the library and reopen this photo.") {
        guard invalidationMessage == nil else { return }
        isAwaitingIndex = false
        invalidationMessage = message
        signInTask?.cancel()
        stateTask?.cancel()
        decodeTask?.cancel()
        thumbnailDecodeTask?.cancel()
        cancelNeighborDecodes()
        stopTransferTracking()
        Task { await session.close() }
        abandonMove()
    }

    @discardableResult
    func close() -> Bool {
        guard !isClosing else { return false }
        isClosing = true
        signInTask?.cancel()
        stateTask?.cancel()
        decodeTask?.cancel()
        thumbnailDecodeTask?.cancel()
        cancelNeighborDecodes()
        stopTransferTracking()
        Task { await session.close() }
        abandonMove()
        return true
    }

    private func cancelNeighborDecodes() {
        for task in neighborDecodeTasks.values { task.cancel() }
        neighborDecodeTasks.removeAll()
        for task in neighborPreviewTasks.values { task.cancel() }
        neighborPreviewTasks.removeAll()
    }

    /// Follows byte progress of the displayed photo's full-resolution transfer while it loads,
    /// and marks the load stalled when no data arrives for `ViewerStatus.stallInterval`.
    private func trackTransfer(_ next: PhotoViewerState) {
        let resource: FullImageResource? = if next.videoResource == nil, next.fullImageStatus == .loading {
            next.item?.fullImageResource(in: next.contentScope)
        } else { nil }
        guard resource != transferResource else { return }
        stopTransferTracking()
        guard let resource else { return }
        transferResource = resource
        lastTransferActivity = .now
        let repository = repository
        transferTask = Task { [weak self] in
            for await progress in await repository.fullImageProgress(resource) {
                guard !Task.isCancelled, let self, self.transferResource == resource else { return }
                self.receiveTransfer(progress)
            }
        }
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.transferResource == resource else { return }
                let stalled = self.lastTransferActivity.duration(to: .now) >= ViewerStatus.stallInterval
                if self.transferStalled != stalled { self.transferStalled = stalled }
            }
        }
    }

    /// Progress callbacks can arrive out of order; only forward movement counts.
    private func receiveTransfer(_ progress: TransferProgress) {
        guard progress.completedBytes > (transfer?.completedBytes ?? -1) else { return }
        lastTransferActivity = .now
        if transferStalled { transferStalled = false }
        if progress.completedBytes > 0, !networkLoaded { networkLoaded = true }
        let percent = { (value: TransferProgress?) in value?.fractionCompleted.map { Int($0 * 100) } }
        // Without a known size the status shows received bytes; limit updates to about 100 kB steps.
        if let current = transfer, progress.totalBytes != nil, percent(current) == percent(progress) { return }
        if let current = transfer, progress.totalBytes == nil,
           progress.completedBytes - current.completedBytes < 100_000 { return }
        transfer = progress
    }

    private func stopTransferTracking() {
        transferTask?.cancel()
        stallTask?.cancel()
        transferTask = nil
        stallTask = nil
        transferResource = nil
        if transfer != nil { transfer = nil }
        if transferStalled { transferStalled = false }
    }

    /// Video player state for the displayed item. A final playback failure is noted once per item.
    func noteVideoPlayback(_ status: VideoPlaybackStatus, generation: UInt64) {
        guard let state, state.selection.generation == generation, !isClosing else { return }
        videoPlayback = status
        guard case .failed(let message) = status, let item = state.item,
              item.id != lastFullImageFailureItemID else { return }
        lastFullImageFailureItemID = item.id
        guard activity.connectionIsHealthy else { return }
        activity.notice("Couldn't play \(item.filename ?? "video")", detail: message, key: "viewer:\(item.id)")
    }

    /// Notes, once per photo, that the opened photo's full resolution failed to load. Skipped
    /// unless the NAS is connected, and for cache-only attempts (signing in, metadata not yet
    /// verified, or offline), where a missing original is expected and a network attempt follows.
    private func noteFullImageFailure(_ next: PhotoViewerState) {
        guard case .failure(let message) = next.fullImageStatus, let item = next.item,
              next.allowNetwork, next.metadataVerified,
              item.id != lastFullImageFailureItemID else { return }
        lastFullImageFailureItemID = item.id
        guard activity.connectionIsHealthy else { return }
        activity.notice("Couldn't load the original of \(item.filename ?? "photo")", detail: message,
                        key: "viewer:\(item.id)")
    }

    private func receive(_ next: PhotoViewerState) {
        guard !next.isClosed else { return }
        if let item = next.item { lastItem = item }
        if currentGeneration != next.selection.generation {
            let sameItem = state?.selection.itemID != nil && state?.selection.itemID == next.selection.itemID
            currentGeneration = next.selection.generation
            lastThumbnailData = nil
            lastFullData = nil
            hasDisplayedFullImage = false
            adoptedNeighborPreview = false
            decodeTask?.cancel()
            thumbnailDecodeTask?.cancel()
            decodeFailure = nil
            isDecodingFullImage = false
            if !sameItem {
                isDisplayingFullResolution = false
                if next.selection.itemID == originalItemID {
                    image = source.image
                    displayedTier = image == nil ? nil : .thumbnail(thumbnailSize)
                } else if let identity = next.thumbnailIdentity {
                    image = decodedNeighborPreviews[identity] ?? decodedThumbnails[identity]
                    adoptedNeighborPreview = decodedNeighborPreviews[identity] != nil
                    displayedTier = image == nil ? nil : .thumbnail(adoptedNeighborPreview ? .xl : thumbnailSize)
                } else {
                    image = nil
                    displayedTier = nil
                }
                zoom = 1
            }
            canvasController.resetForSelection(next.selection.generation, image: image,
                                               itemID: next.selection.itemID)
            videoPlayback = nil
            networkLoaded = false
        }
        state = next
        onInfoItemChanged?(next.item)
        noteFullImageFailure(next)
        trackTransfer(next)
        if let data = next.fullImageData, lastFullData != data {
            lastFullData = data
            decodeFull(data, selection: next.selection)
        }
        if let data = next.thumbnailData, lastThumbnailData != data,
           !hasDisplayedFullImage, next.selection == state?.selection,
           !adoptedNeighborPreview || next.thumbnailIsLargePreview {
            lastThumbnailData = data
            decodeThumbnail(data, selection: next.selection)
        }
        prepareNeighborThumbnails(next)
        finishShownMove()
    }

    private func prepareNeighborThumbnails(_ state: PhotoViewerState) {
        var wanted: Set<String> = []
        if let identity = state.thumbnailIdentity { wanted.insert(identity) }
        let neighbors = [state.previousNeighbor, state.nextNeighbor].compactMap { $0 }
            + state.thumbnailLookahead
        for neighbor in neighbors {
            let identity = neighbor.thumbnailIdentity
            wanted.insert(identity)
            if let data = neighbor.largePreviewData, neighborPreviewData[identity] != data {
                neighborPreviewTasks[identity]?.cancel()
                neighborPreviewData[identity] = data
                neighborPreviewTasks[identity] = Task { [weak self] in
                    let decoded = await DecodedImages.shared.image(from: data, maxPixel: 1600)
                    guard !Task.isCancelled, let self else { return }
                    self.neighborPreviewTasks[identity] = nil
                    if let decoded { self.decodedNeighborPreviews[identity] = decoded }
                }
            }
            guard let data = neighbor.thumbnailData,
                  decodedThumbnails[identity] == nil,
                  neighborDecodeTasks[identity] == nil else { continue }
            neighborDecodeTasks[identity] = Task { [weak self] in
                let decoded = await DecodedImages.shared.image(from: data, maxPixel: 1600)
                guard !Task.isCancelled, let self else { return }
                self.neighborDecodeTasks[identity] = nil
                guard let decoded else { return }
                self.finishNeighborThumbnailDecode(decoded, identity: identity)
            }
        }
        for (identity, task) in neighborDecodeTasks where !wanted.contains(identity) {
            task.cancel()
            neighborDecodeTasks[identity] = nil
        }
        for identity in decodedThumbnails.keys where !wanted.contains(identity) {
            decodedThumbnails[identity] = nil
        }
        for (identity, task) in neighborPreviewTasks where !wanted.contains(identity) {
            task.cancel()
            neighborPreviewTasks[identity] = nil
        }
        for identity in neighborPreviewData.keys where !wanted.contains(identity) {
            neighborPreviewData[identity] = nil
            decodedNeighborPreviews[identity] = nil
        }
    }

    func finishNeighborThumbnailDecode(_ decoded: NSImage, identity: String) {
        decodedThumbnails[identity] = decoded
        guard state?.thumbnailIdentity == identity, !hasDisplayedFullImage,
              image == nil else { return }
        isDisplayingFullResolution = false
        image = decoded
        displayedTier = .thumbnail(thumbnailSize)
    }

    private func decodeThumbnail(_ data: Data, selection: PhotoViewerSelection) {
        thumbnailDecodeTask?.cancel()
        let tier = ViewerImageTier.thumbnail(state?.thumbnailIsLargePreview == true ? .xl : thumbnailSize)
        thumbnailDecodeTask = Task { [weak self] in
            guard let decoded = await DecodedImages.shared.image(from: data, maxPixel: 1600),
                  !Task.isCancelled, self?.state?.selection == selection,
                  self?.hasDisplayedFullImage == false else { return }
            self?.isDisplayingFullResolution = false
            self?.image = decoded
            self?.displayedTier = tier
            if let identity = self?.state?.thumbnailIdentity {
                self?.decodedThumbnails[identity] = decoded
            }
        }
    }

    private func decodeFull(_ data: Data, selection: PhotoViewerSelection) {
        decodeTask?.cancel()
        isDecodingFullImage = true
        SynologyDiagnostics.decoding.debug(
            "Starting full-size decode item_id=\(selection.itemID ?? -1, privacy: .public) bytes=\(data.count, privacy: .public) generation=\(selection.generation, privacy: .public)"
        )
        let filename = state?.item?.filename
        decodeTask = Task { [weak self] in
            do {
                let bitmap = try await FullImageDecoder.shared.decode(data, filename: filename)
                guard !Task.isCancelled, self?.state?.selection == selection else { return }
                let displayBitmap = try bitmap.rotatedForDisplay(
                    quarterTurns: self?.state?.item?.displayQuarterTurns(fileOrientation: FullImageDecoder.fileOrientation(data, filename: filename)) ?? 0
                )
                SynologyDiagnostics.decoding.info(
                    "Full-size decode succeeded item_id=\(selection.itemID ?? -1, privacy: .public) width=\(bitmap.image.width, privacy: .public) height=\(bitmap.image.height, privacy: .public) generation=\(selection.generation, privacy: .public)"
                )
                self?.isDisplayingFullResolution = true
                self?.displayedTier = .full
                self?.image = NSImage(cgImage: displayBitmap.image,
                                      size: NSSize(width: displayBitmap.image.width,
                                                   height: displayBitmap.image.height))
                self?.hasDisplayedFullImage = true
                self?.thumbnailDecodeTask?.cancel()
                self?.decodeFailure = nil
                self?.isDecodingFullImage = false
            } catch is CancellationError {
                SynologyDiagnostics.decoding.debug(
                    "Full-size decode cancelled item_id=\(selection.itemID ?? -1, privacy: .public) generation=\(selection.generation, privacy: .public)"
                )
                return
            } catch {
                guard !Task.isCancelled, self?.state?.selection == selection else { return }
                SynologyDiagnostics.decoding.error(
                    "Full-size decode failed item_id=\(selection.itemID ?? -1, privacy: .public) generation=\(selection.generation, privacy: .public) error=\(error.logSummary, privacy: .public)"
                )
                self?.decodeFailure = reportedFailure(error, operation: "Image decoding")
                self?.isDecodingFullImage = false
            }
        }
    }

    private static let dateFormatter = CaptureWallTimeFormatter.make()

    private static func rotatedImage(_ source: NSImage, direction: PhotoRotationDirection) -> NSImage {
        let output = NSImage(size: NSSize(width: source.size.height, height: source.size.width))
        output.lockFocus()
        let transform = NSAffineTransform()
        transform.translateX(by: output.size.width / 2, yBy: output.size.height / 2)
        transform.rotate(byDegrees: direction == .clockwise ? -90 : 90)
        transform.translateX(by: -source.size.width / 2, yBy: -source.size.height / 2)
        transform.concat()
        source.draw(in: NSRect(origin: .zero, size: source.size))
        output.unlockFocus()
        return output
    }
}
