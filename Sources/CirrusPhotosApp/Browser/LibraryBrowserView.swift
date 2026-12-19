import AppKit
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

enum BrowserSelectionCommand {
    case move(LibrarySelectionDirection, extending: Bool)
    case selectAll
    case openSelected
    case toggleFavorite
    case endExtension
}

/// Immutable snapshot of browser command context published to the shell.
struct BrowserCommandSnapshot: Sendable {
    let owner: UUID
    let active: Bool
    let canOpen: Bool
    let canToggleFavorite: Bool
    let collection: PhotoCollectionDescriptor
    let indexFingerprint: String?
    let selectionGeneration: String?
    let selectedOrdinals: IndexSet
    let knownItemIDsByOrdinal: [Int: Int64]
    var timeline: TimelineSnapshot? = nil
    var authority: PhotoSelectionAuthority? = nil
    var sourceAlbumID: Int64? = nil
    /// The selection's favorite mark from its loaded photos; nil when it must be resolved.
    var displayedFavorite: FavoriteMark? = nil

    func captureSelection(timeline fallback: TimelineSnapshot?) -> PhotoSelectionSnapshot? {
        guard let timeline = timeline ?? fallback else { return nil }
        return PhotoSelectionSnapshot(collection: collection, timeline: timeline,
            timelineFingerprint: indexFingerprint ?? timeline.fingerprint,
            selectedOrdinals: selectedOrdinals, knownItemIDsByOrdinal: knownItemIDsByOrdinal, authority: authority)
    }

    static let inactive = BrowserCommandSnapshot(
        owner: UUID(),
        active: false,
        canOpen: false,
        canToggleFavorite: false,
        collection: .library(.personal),
        indexFingerprint: nil,
        selectionGeneration: nil,
        selectedOrdinals: IndexSet(),
        knownItemIDsByOrdinal: [:]
    )
}

struct BrowserSelectionState: Equatable {
    var selection = LibrarySelection()
    var descriptorFingerprint: String?
    var membershipRevision = 0
    var membershipSignatures: [Int: Int] = [:]
    /// The collection this selection was carried from when a filter or stacking change replaced
    /// it; the browser then keeps the selected photo where it was on screen.
    var carriedFrom: PhotoCollectionDescriptor?

    var generation: String? { descriptorFingerprint.map { "\($0):\(membershipRevision)" } }

    mutating func bind(to fingerprint: String) {
        guard descriptorFingerprint != fingerprint else { return }
        descriptorFingerprint = fingerprint
        membershipRevision = 0
        membershipSignatures.removeAll()
        selection.bind(to: "\(fingerprint):0")
    }

    /// Keeps the selected items selected; an item that is now a hidden stack file selects its stack.
    mutating func rebaseFilter(to fingerprint: String, oldMembership: [[Int64]], newMembership: [[Int64]],
                               stackMembers: [Int64: [Int64]] = [:]) {
        let oldIDs = oldMembership.flatMap { $0 }
        let selected = Set(selection.indexes.compactMap { oldIDs.indices.contains($0) ? oldIDs[$0] : nil })
        let newIDs = newMembership.flatMap { $0 }
        if descriptorFingerprint == fingerprint {
            membershipRevision += 1
            if let generation { selection.bind(to: generation) }
        } else {
            bind(to: fingerprint)
        }
        selection.replace(with: IndexSet(newIDs.enumerated().compactMap { offset, id in
            selected.contains(id) || (stackMembers[id] ?? []).contains(where: selected.contains) ? offset : nil
        }))
        membershipSignatures.removeAll()
    }

    @discardableResult
    mutating func reconcileMembership(_ updates: [Int: Int]) -> Bool {
        let changed = updates.contains { section, signature in
            membershipSignatures[section] != nil && membershipSignatures[section] != signature
        }
        if changed {
            membershipRevision += 1
            if let generation { selection.bind(to: generation) }
        }
        for (section, signature) in updates { membershipSignatures[section] = signature }
        return changed
    }
}

struct BrowserMarqueeSelection {
    let baseline: IndexSet
    let toggles: Bool
    private(set) var knownFrames: [Int: CGRect] = [:]

    mutating func update(rectangle: CGRect, loadedFrames: [Int: CGRect]) -> IndexSet {
        for (ordinal, frame) in loadedFrames { knownFrames[ordinal] = frame }
        let hits = IndexSet(knownFrames.compactMap { $0.value.intersects(rectangle) ? $0.key : nil })
        guard toggles else { return hits }
        var result = baseline
        result.formSymmetricDifference(hits)
        return result
    }
}

struct BrowserPendingOpen: Equatable {
    let ordinal: Int
    let generation: String?
    let selectionEpoch: UInt64

    func matches(selection: LibrarySelection, generation: String?, selectionEpoch: UInt64) -> Bool {
        selection.count == 1 && selection.contains(ordinal) && self.generation == generation &&
            self.selectionEpoch == selectionEpoch
    }
}

struct BrowserPointerInteraction {
    private(set) var start: CGPoint?
    private(set) var current: CGPoint?
    private(set) var dragging = false
    var isActive: Bool { start != nil }
    var rectangle: CGRect? {
        guard dragging, let start, let current else { return nil }
        return CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                      width: abs(current.x - start.x), height: abs(current.y - start.y))
    }

    mutating func begin(at point: CGPoint) {
        start = point; current = point; dragging = false
    }

    mutating func drag(to point: CGPoint, threshold: CGFloat = 3) -> CGRect? {
        current = point
        if let start, !dragging,
           hypot(point.x - start.x, point.y - start.y) >= threshold { dragging = true }
        return rectangle
    }

    mutating func move(to point: CGPoint) -> CGRect? {
        current = point
        return rectangle
    }

    mutating func finish(at point: CGPoint) -> CGRect? {
        current = point
        return rectangle
    }

    mutating func cancel() {
        start = nil; current = nil; dragging = false
    }
}

/// Where the first selected photo on screen sits, so a browser that replaces this one after a
/// filter or stacking change can keep that photo in place.
struct BrowserSelectionFocus {
    let collection: PhotoCollectionDescriptor
    /// The photo's position among the selected ordinals.
    let rank: Int
    /// Its distance from the top of the viewport.
    let offset: Double
}

@MainActor
final class LibraryBrowserBridge: ObservableObject {
    /// Written by the shown browser as it scrolls or its selection changes; not observed.
    var selectionFocus: BrowserSelectionFocus?
    var revealHandler: ((BrowserRevealRequest, @escaping (CGRect?) -> Void) -> Void)?
    var focusHandler: (() -> Void)?

    /// A reveal may wait for its page's metadata, which can be slow or offline.
    /// Callers such as the viewer close animation fall back after this deadline.
    static let revealDeadline: Duration = .milliseconds(300)

    func reveal(_ request: BrowserRevealRequest, completion: @escaping (CGRect?) -> Void = { _ in }) {
        guard let revealHandler else { completion(nil); return }
        final class CompletionGate {
            var completed = false
            let completion: (CGRect?) -> Void
            init(_ completion: @escaping (CGRect?) -> Void) { self.completion = completion }
            func finish(_ rect: CGRect?) {
                guard !completed else { return }
                completed = true
                completion(rect)
            }
        }
        let gate = CompletionGate(completion)
        revealHandler(request) { gate.finish($0) }
        Task { @MainActor in
            try? await Task.sleep(for: Self.revealDeadline)
            gate.finish(nil)
        }
    }

    func focusTimeline() { focusHandler?() }
}

struct LibraryBrowserView: View {
    let collection: PhotoCollectionDescriptor
    var restorationAnchor: PhotoTimelineRestorationAnchor?
    let bridge: LibraryBrowserBridge
    var pinnedAlbumIDs: [Int64] = []
    var contentTopInset: CGFloat = 0
    var hidesEmptyCollectionState = false
    var customHeader: BrowserHeaderConfiguration?
    var uploadFolderName: String?
    var onOpenPhoto: (PhotoViewerOpenRequest) -> Void = { _ in }
    var onRestorationAnchorChanged: (PhotoTimelineRestorationAnchor) -> Void = { _ in }
    /// Switches the library to folder view; offered when the NAS allows only folders.
    var onBrowseFolders: (() -> Void)?
    @Environment(LibraryModel.self) private var library
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var infoPanel: InfoPanelModel
    @EnvironmentObject private var libraryFilter: LibraryFilterModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var showingSharing = false
    /// Held, not observed: scrolling past days re-renders only the scrubber.
    @State private var daySelection = BrowserDaySelection()
    /// Held, not observed: dragging the scrubber scrolls without re-rendering the browser.
    @State private var dayJumps = BrowserDayJumps()
    /// Identifies this browser's upload thumbnail polls, which stop when it goes away.
    @State private var uploadOwner = UUID()

    private var isAlbum: Bool { library.capabilities(for: collection).sourceAlbumID != nil || library.capabilities(for: collection).isIncoming }
    private var upload: PhotoUploadDrop? {
        let destination: PhotoUploadDestination
        switch collection {
        case .library(let space): destination = .timeline(space)
        case .album(let id): destination = .album(id)
        case .folder(let id, let space): destination = .folder(id, space: space)
        default: return nil
        }
        guard let repository = library.repository else { return nil }
        return PhotoUploadDrop(destination: destination, destinationName: uploadFolderName, repository: repository,
                               uploads: library.session.uploads, owner: uploadOwner) { [weak library] in await library?.reload() }
    }
    private var browserHeader: BrowserHeaderConfiguration? { customHeader ?? albumHeader }
    private var shouldHideEmptyCollectionState: Bool {
        hidesEmptyCollectionState && !collection.isLibraryFilter &&
            library.timelineVerified(for: collection) && library.error(for: collection) == nil
    }
    private var albumHeader: BrowserHeaderConfiguration? {
        guard isAlbum else { return nil }
        let model = AlbumHeaderModel(album: library.album(for: collection))
        return BrowserHeaderConfiguration(identity: AnyHashable(model), height: AlbumHeaderModel.height) { repository, width in
            AnyView(AlbumHeaderView(model: model, repository: repository, width: width, onManageSharing: { showingSharing = true }))
        }
    }
    /// The collection an empty view describes. A filter or stacked view shows its source, which holds
    /// the connection state and the kind of content.
    private var emptySource: PhotoCollectionDescriptor {
        collection.isLibraryFilter ? libraryFilter.sourceCollection ?? collection : collection
    }
    private var emptyTitle: String {
        if isAlbum { return library.albumName(for: collection) ?? "Album" }
        return emptySource.favoriteOnly ? "No favorites" : "No photos"
    }
    private var emptySymbol: String {
        if isAlbum { return "rectangle.stack" }
        return emptySource.favoriteOnly ? "heart" : "photo"
    }
    private var emptyDescription: String {
        if library.error(for: emptySource) != nil { return "Cached collection is empty. Connection unavailable." }
        guard library.timelineVerified(for: emptySource) else { return "Cached collection is empty. Checking Cirrus…" }
        if isAlbum { return "This album is empty." }
        if emptySource.folderID != nil { return "This folder contains no photos." }
        return emptySource.favoriteOnly ? "No photos are marked as favorites." : (emptySource.space == .shared ? "Shared Space is empty." : "Personal Space is empty.")
    }
    private var filterFailure: String? { collection.isLibraryFilter ? libraryFilter.failureText : nil }
    private var isLoadingStackedView: Bool {
        collection.isLibraryFilter && libraryFilter.isLoadingStackedView && filterFailure == nil &&
            library.timelineVerified(for: emptySource) && library.error(for: emptySource) == nil
    }
    private var loadingText: String {
        if isAlbum { return "Opening album…" }
        return emptySource.favoriteOnly ? "Opening favorites…" : "Opening library…"
    }

    private var emptyState: some View {
        Group {
            if library.snapshot(for: collection) == nil {
                if let error = library.error(for: collection) {
                    ContentUnavailableView {
                        Label("Album unavailable", systemImage: "photo.badge.exclamationmark")
                    } description: { Text(error) }
                    actions: {
                        Button("Try Again") { Task { await library.reload() } }.disabled(library.isLoading)
                    }
                } else { ProgressView(loadingText) }
            } else if isLoadingStackedView {
                ProgressView(loadingText)
            } else {
                ContentUnavailableView {
                    Label(collection.isLibraryFilter && libraryFilter.hasCriteria ? (libraryFilter.progress.remaining == 0 ? "No matches in library" : "No matches in loaded sections") : emptyTitle,
                          systemImage: emptySymbol)
                } description: {
                    if let failure = filterFailure {
                        Text(failure)
                    } else {
                        Text(collection.isLibraryFilter && libraryFilter.hasCriteria ? libraryFilter.coverageText : emptyDescription)
                    }
                }
                actions: {
                    if collection.isLibraryFilter && libraryFilter.hasCriteria && libraryFilter.progress.hasInitialUnverifiedSection {
                        Button("Load More Results") { libraryFilter.loadInitialBatch() }
                    }
                    if filterFailure != nil {
                        Button("Try Again") { libraryFilter.retryFailed() }
                    }
                }
            }
        }
        .detailPlaceholder(topInset: contentTopInset)
    }

    var body: some View {
        let _ = ModelChangeSignposts.body("Library browser body")
        Group {
            if let repository = library.repository,
               (browserHeader != nil || !(library.snapshot(for: collection)?.timeline.days.isEmpty ?? true)) {
                let snapshot = library.snapshot(for: collection) ?? TimelineSnapshot(sections: [])
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        LibraryBrowserScrollView(snapshot: snapshot,
                                             header: browserHeader,
                                             emptyContent: snapshot.timeline.days.isEmpty && !shouldHideEmptyCollectionState ? AnyView(emptyState) : nil,
                                             authority: library.selectionAuthority(for: collection),
                                             sourceAlbumID: library.capabilities(for: collection).sourceAlbumID,
                                             allowsPersonalActions: library.capabilities(for: collection).allowsPersonalActions,
                                             allowsAlbumMembership: library.capabilities(for: collection).allowsAlbumMembership,
                                             allowsDownloads: library.capabilities(for: collection).allowsDownloads,
                                             allowsFileDrag: library.capabilities(for: collection).allowsSpaceItemActions,
                                             filterMembership: library.filterMembership(for: collection),
                                             filterAuthority: library.filterAuthority(for: collection),
                                             stackMembers: library.stackMembers(for: collection),
                                             stackSummaries: library.stackSummaries(for: collection),
                                             collection: collection,
                                             upload: upload,
                                             revision: library.snapshotRevision(for: collection),
                                             retryRevision: library.retryRevision,
                                             repository: repository, session: library.session,
                                             allowNetwork: library.timelineVerified(for: collection),
                                             thumbnailSize: preferences.thumbnailSize,
                                             itemsPerRow: preferences.itemsPerRow,
                                             cropsThumbnailsToSquare: preferences.cropsThumbnailsToSquare,
                                             groupsByDay: preferences.groupsByDay,
                                             selectionState: library.selectionState(for: collection),
                                             restorationAnchor: restorationAnchor,
                                             bridge: bridge,
                                             dayJumps: dayJumps,
                                             unavailableOffline: library.error(for: collection) != nil || library.authenticationFailed,
                                             colorScheme: colorScheme,
                                             contentTopInset: contentTopInset,
                                             onOpenPhoto: onOpenPhoto,
                                             onAlbumMenu: { menu, selection in
                                                 library.addAlbumMembershipMenu(to: menu, captured: selection, pinnedIDs: pinnedAlbumIDs)
                                             },
                                             onAnnotationMenu: { menu, selection in
                                                 if let target = library.browserAnnotationTarget(selection) {
                                                     library.addAnnotationMenus(to: menu, target: target,
                                                         favorite: library.contextMenuFavorite(selection))
                                                 }
                                             },
                                             onDownload: { selection, kind, choose, files in
                                                 library.downloadSelection(selection, kind: kind, choose: choose, files: files)
                                             },
                                             onCopy: { selection in
                                                 library.copySelectionText(selection)
                                             },
                                             onDelete: { selection in
                                                 library.beginItemDeletion(captured: selection)
                                             },
                                             onEdit: { selection, photo, application, files in
                                                 library.editSelection(selection, photo: photo, application: application, files: files)
                                             },
                                             onSelectionStateChanged: { state in
                                                 library.setSelectionState(state, for: collection)
                                                 infoPanel.updateBrowserContext(
                                                     repository: library.repository,
                                                     snapshot: library.snapshot(for: collection),
                                                     collection: collection,
                                                     selection: state.selection.indexes)
                                             },
                                             onCommandStateChanged: { snapshot, handler in
                                                 library.installBrowserCommands(snapshot: snapshot, handler: handler)
                                             },
                                             onRestorationAnchorChanged: onRestorationAnchorChanged,
                                             onFilterEdgeDemand: { sections, direction, generation in
                                                 guard collection.isLibraryFilter else { return }
                                                 libraryFilter.edgeDemand(syntheticSectionIndices: sections,
                                                                          direction: direction,
                                                                          userScrollGeneration: generation)
                                             },
                                             onRetry: { Task { await library.reload() } }) { day in
                        if daySelection.day != day, snapshot.timeline.days.contains(where: { $0.id == day }) {
                            daySelection.day = day
                        }
                    }
                        if !snapshot.timeline.days.isEmpty {
                            BrowserTimelineNavigator(daySelection: daySelection, timeline: snapshot.timeline,
                                                     alwaysVisible: preferences.alwaysShowsTimeline) { day in
                                dayJumps.request(day)
                            }
                                .frame(width: 72)
                                .padding(.top, contentTopInset + 16)
                                .padding(.bottom, 16)
                                .padding(.trailing, 6)
                        }
                    }
                }
            } else if library.snapshot(for: collection)?.timeline.days.isEmpty == true {
                if shouldHideEmptyCollectionState {
                    Color.clear
                } else {
                    emptyState
                }
            } else if library.snapshot(for: collection) == nil, library.timelineDenied(for: collection), let onBrowseFolders {
                ContentUnavailableView {
                    Label("Timeline unavailable", systemImage: "folder")
                } description: {
                    Text("You do not have permission to use Timeline View in Shared Space. Browse its folders instead.")
                } actions: {
                    Button("Browse Folders", action: onBrowseFolders)
                }
                .detailPlaceholder(topInset: contentTopInset)
            } else if let error = library.error(for: collection), library.snapshot(for: collection) == nil {
                ContentUnavailableView {
                    Label(isAlbum ? "Album unavailable" : "Library unavailable",
                          systemImage: "photo.badge.exclamationmark")
                } description: {
                    Text(error).textSelection(.enabled)
                } actions: {
                    Button("Try Again") { Task { await library.reload() } }.disabled(library.isLoading)
                }
                .detailPlaceholder(topInset: contentTopInset)
            } else {
                ProgressView(loadingText)
                    .detailPlaceholder(topInset: contentTopInset)
            }
        }
        .sheet(isPresented: $showingSharing) {
            if let albumID = library.capabilities(for: collection).sourceAlbumID, let repository = library.repository {
                AlbumSharingSheet(albumID: albumID, repository: repository, activity: library.activity)
                    .focusRingsOnlyForKeyboardNavigation()
            }
        }
        .background(FileUploadTarget(upload: upload))
        .onDisappear { library.session.uploads.cancelThumbnailPolling(owner: uploadOwner) }
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: library.snapshotRevision(for: collection)) { _, _ in
            guard let timeline = library.snapshot(for: collection)?.timeline,
                  let index = timeline.index(keeping: daySelection.day) else { daySelection.day = nil; return }
            let day = timeline.days[index].id
            if daySelection.day != day { daySelection.day = day }
        }
    }
}

struct BrowserHeaderConfiguration {
    let identity: AnyHashable
    let height: (CGFloat) -> CGFloat
    let content: (CachedPhotosRepository, CGFloat) -> AnyView
}

struct LibraryBrowserScrollView: NSViewRepresentable {
    let snapshot: TimelineSnapshot
    let header: BrowserHeaderConfiguration?
    let emptyContent: AnyView?
    let authority: PhotoSelectionAuthority?
    let sourceAlbumID: Int64?
    let allowsPersonalActions: Bool
    let allowsAlbumMembership: Bool
    let allowsDownloads: Bool
    let allowsFileDrag: Bool
    let filterMembership: [[Int64]]?
    let filterAuthority: [[Bool]]?
    /// The number of files in each stack, by the item ID shown for it.
    let stackMembers: [Int64: [Int64]]
    /// Each stack's favorites and file types, by the item ID shown for it.
    let stackSummaries: [Int64: PhotoStackSummary]
    let collection: PhotoCollectionDescriptor
    let upload: PhotoUploadDrop?
    let revision: Int
    let retryRevision: Int
    let repository: CachedPhotosRepository
    let session: AppSession
    let allowNetwork: Bool
    let thumbnailSize: ThumbnailSize
    let itemsPerRow: Int
    let cropsThumbnailsToSquare: Bool
    let groupsByDay: Bool
    let selectionState: BrowserSelectionState
    let restorationAnchor: PhotoTimelineRestorationAnchor?
    let bridge: LibraryBrowserBridge
    let dayJumps: BrowserDayJumps
    let unavailableOffline: Bool
    let colorScheme: ColorScheme
    let contentTopInset: CGFloat
    let onOpenPhoto: (PhotoViewerOpenRequest) -> Void
    let onAlbumMenu: (NSMenu, BrowserCommandSnapshot) -> Void
    let onAnnotationMenu: (NSMenu, BrowserCommandSnapshot) -> Void
    let onDownload: (BrowserCommandSnapshot, PhotoDownloadKind, Bool, PhotoFileKind?) -> Void
    let onCopy: (BrowserCommandSnapshot) -> Void
    let onDelete: (BrowserCommandSnapshot) -> Void
    let onEdit: (BrowserCommandSnapshot, PhotoItem?, URL, PhotoFileKind?) -> Void
    let onSelectionStateChanged: (BrowserSelectionState) -> Void
    let onCommandStateChanged: (BrowserCommandSnapshot, ((BrowserSelectionCommand) -> Void)?) -> Void
    let onRestorationAnchorChanged: (PhotoTimelineRestorationAnchor) -> Void
    let onFilterEdgeDemand: ([Int], LibraryFilterScanDirection, UInt64) -> Void
    let onRetry: () -> Void
    let onVisibleDay: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = TimelineScrollView()
        scroll.upload = upload
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentView.postsBoundsChangedNotifications = true
        let document = FlippedDocumentView()
        let overlay = SelectionOverlayView()
        document.overlay = overlay
        document.addSubview(overlay)
        scroll.documentView = document
        scroll.keyboardResponder = document
        document.timelineScrollView = scroll
        context.coordinator.scroll = scroll
        context.coordinator.document = document
        document.fileDragHitTest = { [weak coordinator = context.coordinator] point in
            coordinator?.isFileDragOrigin(at: point) ?? false
        }
        document.cancelFileDrag = { [weak coordinator = context.coordinator] in
            coordinator?.cancelFileDragGesture()
        }
        document.fileDragHandler = { [weak coordinator = context.coordinator] point, event in
            coordinator?.beginFileDrag(at: point, event: event) ?? false
        }
        document.contextMenuHandler = { [weak coordinator = context.coordinator] point in
            coordinator?.contextMenu(at: point)
        }
        document.commandHandler = { [weak coordinator = context.coordinator] command in
            coordinator?.perform(command)
        }
        document.copyHandler = { [weak coordinator = context.coordinator] in coordinator?.copySelection() }
        document.canCopyHandler = { [weak coordinator = context.coordinator] in coordinator?.canCopySelection ?? false }
        scroll.focusChanged = { [weak coordinator = context.coordinator] active in
            coordinator?.publishCommandState(active: active)
        }
        document.interaction = { [weak coordinator = context.coordinator] phase in
            coordinator?.interact(phase)
        }
        // Scrolling changes the clip view's bounds; window resizes that SwiftUI does not report
        // (entering full screen) change only its frame.
        scroll.contentView.postsFrameChangedNotifications = true
        context.coordinator.observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: scroll.contentView, queue: .main) {
                [weak coordinator = context.coordinator] _ in
                MainActor.assumeIsolated { coordinator?.viewportChanged() }
            }
        }
        context.coordinator.configure(self)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        if let scroll = nsView as? TimelineScrollView { scroll.upload = upload }
        context.coordinator.configure(self)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stop()
    }

}

/// The scrubber's selected day, shared by reference between the browser and its scrubber.
@MainActor
final class BrowserDaySelection: ObservableObject {
    @Published var day: String?
}

/// Scrubber jumps, delivered straight to the browser's scroll coordinator. The latest
/// request stays readable so a jump made before the timeline is laid out still applies.
@MainActor
final class BrowserDayJumps {
    private(set) var latest: DayJumpRequest?
    var onRequest: (() -> Void)?

    func request(_ dayID: String) {
        latest = DayJumpRequest(dayID: dayID)
        onRequest?()
    }
}

/// Observes the selected day so only the scrubber re-renders as the visible day changes.
private struct BrowserTimelineNavigator: View {
    @ObservedObject var daySelection: BrowserDaySelection
    let timeline: Timeline
    let alwaysVisible: Bool
    let onJump: (String) -> Void

    var body: some View {
        TimelineNavigator(timeline: timeline, selected: Binding(
            get: { timeline.index(keeping: daySelection.day) ?? 0 },
            set: { index in
                guard timeline.days.indices.contains(index) else { return }
                let day = timeline.days[index].id
                daySelection.day = day
                onJump(day)
            }
        ), alwaysVisible: alwaysVisible)
    }
}
