import PhotoCache
import SwiftUI
import SynologyAPI

struct AppShellView: View {
    @Environment(LibraryModel.self) private var model
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var infoPanel: InfoPanelModel
    @EnvironmentObject private var libraryFilter: LibraryFilterModel
    @EnvironmentObject private var timelineSectionLoad: TimelineSectionLoadModel
    /// Not observed: the shell only drives sync and must not re-render on its progress.
    @Environment(\.metadataSyncModel) private var metadataSync
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismissWindow) private var dismissWindow
    @ObservedObject var navigation: NavigationModel
    @ObservedObject var albumPresentation: AlbumPresentationStore
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var viewer: PhotoViewerPresentation?
    /// The unfiltered collection the viewer was opened in.
    @State private var viewerSource: PhotoCollectionDescriptor?
    @State private var indexEntries: [CollectionIndexKind: [CollectionIndexEntry]] = [:]
    @State private var indexErrors: [CollectionIndexKind: String] = [:]
    @State private var personEdit: PersonEditRequest?
    @State private var peopleEditRevision: UInt64 = 0
    @State private var folderDirectoryVerified = false
    @State private var folderDirectory: FolderDirectory?
    @State private var folderDirectoryRequest: Int64?
    @State private var folderError: String?
    @State private var dragOverviewNonce: String?
    @State private var openedMapFilter: PhotoCollectionDescriptor?
    @State private var mapFilterOpenGeneration: UInt64 = 0
    @State private var chrome = WindowChromeMetrics()
    @State private var commandKey = CommandKeyHoldState()
    @State private var lastViewerFollowSelection: PhotoViewerSelection?
    @StateObject private var browserBridge = LibraryBrowserBridge()
    @StateObject private var mapModel = MapBrowserModel()

    init(navigation: NavigationModel, albumPresentation: AlbumPresentationStore) {
        self.navigation = navigation
        self.albumPresentation = albumPresentation
    }

    // Navigation state lives in `NavigationModel`; these forward to it and persist on write.
    private var sidebarSelection: SidebarSelection {
        get { navigation.sidebarSelection } nonmutating set { navigation.sidebarSelection = newValue }
    }
    private var selectedDestination: LibraryDestination { navigation.selectedDestination }
    private var openedAlbum: PhotoCollectionDescriptor? {
        get { navigation.openedAlbum } nonmutating set { navigation.openedAlbum = newValue }
    }
    private var selectedSpace: PhotoSpace {
        get { navigation.selectedSpace } nonmutating set { navigation.selectedSpace = newValue }
    }
    private var showsFolders: Bool {
        get { navigation.showsFolders } nonmutating set { navigation.showsFolders = newValue }
    }
    private var folderPath: [Int64] {
        get { navigation.folderPath } nonmutating set { navigation.folderPath = newValue }
    }
    private var openedIndexEntryIDs: [CollectionIndexKind: Int64] {
        get { navigation.openedIndexEntries } nonmutating set { navigation.openedIndexEntries = newValue }
    }

    /// The collection currently browsed in the detail area, or nil for the Albums
    /// overview and the unfiltered map.
    private var sourceCollection: PhotoCollectionDescriptor? {
        let collection: PhotoCollectionDescriptor? = switch selectedDestination {
        case .personalLibrary:
            if showsFolders { folderDirectoryRequest == (folderPath.last ?? 0) ? folderDirectory.map { .folder($0.folder.id, space: selectedSpace) } : nil }
            else { .library(selectedSpace) }
        case .favorites: .favorites(selectedSpace)
        case .recentlyAdded: .recentlyAdded
        case .people, .subjects, .tags, .places:
            selectedDestination.indexKind.flatMap { kind in openedIndexEntryIDs[kind].map { kind.collection($0, space: selectedSpace) } }
        case .albums: openedAlbum
        case .map: openedMapFilter
        }
        if selectedSpace == .shared && selectedDestination == .recentlyAdded { return nil }
        return collection
    }

    /// The open folder's name while its browser is shown, for File ▸ Upload.
    private var displayedFolderName: String? {
        guard selectedDestination == .personalLibrary, showsFolders, sourceCollection?.folderID != nil else { return nil }
        return folderDirectory?.folder.displayName
    }

    private var selectedCollection: PhotoCollectionDescriptor? {
        libraryFilter.activeCollection(for: sourceCollection) ?? sourceCollection
    }

    /// Activity rows reveal photos of the collection the browser shows, not under a viewer.
    private var activityRevealCollection: PhotoCollectionDescriptor? {
        viewer == nil ? selectedCollection : nil
    }

    private var sourceSnapshotRevision: Int {
        sourceCollection.map { model.snapshotRevision(for: $0) } ?? 0
    }

    private var sourceTimelineVerified: Bool {
        sourceCollection.map { model.timelineVerified(for: $0) } ?? false
    }

    private var isAlbumBrowser: Bool {
        selectedDestination == .albums && openedAlbum != nil
    }

    private var isMapFilterBrowser: Bool {
        sourceCollection?.isMapFilter == true
    }

    private var timelineVerified: Bool {
        selectedCollection.map { model.timelineVerified(for: $0) } ?? false
    }

    private var viewerSnapshotRevision: Int {
        selectedCollection.map { model.viewerSnapshotRevision(for: $0) } ?? 0
    }

    private var snapshotRevision: Int {
        selectedCollection.map { model.snapshotRevision(for: $0) } ?? 0
    }

    var body: some View {
        let _ = ModelChangeSignposts.body("App shell body")
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: Binding(get: { sidebarSelection }, set: select)) {
                sidebarRow("Library", systemImage: "photo.on.rectangle.angled", .personalLibrary)
                Section("Collections") {
                    sidebarRow("Recently Added", systemImage: "clock", .recentlyAdded)
                    sidebarRow("Favorites", systemImage: "heart", .favorites)
                    sidebarRow("People", systemImage: "person.2", .people)
                    sidebarRow("Subjects", systemImage: "square.grid.2x2", .subjects)
                    sidebarRow("Tags", systemImage: "tag", .tags)
                    sidebarRow("Places", systemImage: "mappin.and.ellipse", .places)
                    sidebarRow("Map", systemImage: "map", .map)
                }
                AlbumSidebarSection(presentation: albumPresentation, albums: model.albums,
                                    repository: model.repository, commandKey: commandKey,
                                    showOverviewForDrag: showAlbumsOverviewForDrag, select: select,
                                    isSelected: { sidebarSelection == $0 })
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 320)
        } detail: {
            detail
        }
        .background(DownloadCloseGuard(session: model.session).frame(width: 0, height: 0))
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .background(shellToolbar)
        .onExitCommand {
            model.navigateBack()
        }
        .onAppear { commandKey.start() }
        .onDisappear { commandKey.stop() }
        .onAppear {
            model.activity.revealHandler = { [browserBridge] item, collection in
                let source = sourceCollection ?? collection
                browserBridge.reveal(BrowserRevealRequest(itemID: item.id, dayID: source.membershipDayID(for: item),
                                                          sectionOffsetHint: nil, selectOnCompletion: true))
            }
            configureAlbumPresentation()
            updateBackHandler()
            model.openPlaceHandler = { id, space in openPlace(id, space: space) }
            libraryFilter.configure(library: model, source: sourceCollection)
            timelineSectionLoad.configure(library: model, filter: libraryFilter)
            metadataSync?.configure(library: model)
            metadataSync?.setFocus(sourceCollection)
            updateTimelineSectionLoadSource()
        }
        .onChange(of: activityRevealCollection, initial: true) { _, collection in
            model.activity.revealableCollection = collection
        }
        .onChange(of: selectedCollection, initial: true) { _, collection in
            model.displayedBrowserCollection = collection
        }
        .onChange(of: displayedFolderName, initial: true) { _, name in
            model.displayedFolderName = name
        }
        .onChange(of: selectedDestination) { _, _ in
            updateBackHandler(); updateTimelineSectionLoadSource()
        }
        .onChange(of: selectedSpace) { _, space in
            libraryFilter.clear()
            mapFilterOpenGeneration &+= 1
            if let previous = openedMapFilter {
                openedMapFilter = nil
                Task { await model.closeMapFilter(previous) }
            }
            if selectedDestination == .map { mapModel.start(repository: model.repository, space: space) }
            else { mapModel.stopObservingProjection(); mapModel.invalidateMetadata(restart: false) }
            indexEntries = [:]; folderDirectory = nil; folderDirectoryRequest = nil
            if let collection = sourceCollection { model.ensureCollectionLoaded(collection) }
            if space == .shared { model.ensureCollectionLoaded(.library(.shared)) }
            updateBackHandler(); updateTimelineSectionLoadSource(); updateInfoPanelContext()
        }
        .onChange(of: showsFolders) { _, _ in updateBackHandler(); updateTimelineSectionLoadSource() }
        .onChange(of: folderPath) { _, _ in updateBackHandler(); updateTimelineSectionLoadSource() }
        .task(id: IndexLoadKey(namespace: model.presentationNamespace.map { $0 + ":" + selectedSpace.rawValue }, kind: selectedDestination.indexKind, resetRevision: model.metadataInvalidationRevision, retryRevision: model.retryRevision, editRevision: peopleEditRevision, refreshRevision: model.collectionIndexRevision)) { await loadIndex() }
        .onChange(of: openedIndexEntryIDs) { _, _ in updateBackHandler(); updateTimelineSectionLoadSource() }
        .task(id: FolderLoadKey(namespace: model.presentationNamespace.map { $0 + ":" + selectedSpace.rawValue }, active: selectedDestination == .personalLibrary && showsFolders, id: folderPath.last ?? 0, resetRevision: model.metadataInvalidationRevision, retryRevision: model.retryRevision, refreshRevision: model.folderRefreshRevision)) { await loadFolder() }
        .onChange(of: openedAlbum) { _, _ in
            updateBackHandler(); updateTimelineSectionLoadSource()
        }
        .onChange(of: openedMapFilter) { _, _ in
            updateBackHandler(); updateTimelineSectionLoadSource()
        }
        .onChange(of: sourceCollection) { previous, _ in
            if let previous { model.session.uploads.cancelThumbnailPolling(owner: previous) }
            if let collection = sourceCollection { model.ensureCollectionLoaded(collection) }
            libraryFilter.configure(library: model, source: sourceCollection)
            metadataSync?.setFocus(sourceCollection)
            updateTimelineSectionLoadSource()
        }
        .onChange(of: sourceSnapshotRevision) { _, _ in
            libraryFilter.configure(library: model, source: sourceCollection)
        }
        .onChange(of: sourceTimelineVerified) { _, _ in
            libraryFilter.configure(library: model, source: sourceCollection)
        }
        .onChange(of: preferences.stackingRule, initial: true) { _, rule in
            libraryFilter.setStacking(rule)
        }
        .onChange(of: selectedCollection) { _, collection in
            updateTimelineSectionLoadSource()
            // A filter or stacked view is rebuilt as a new collection when its source timeline changes.
            if let viewer, viewer.collection != collection, viewerSource == sourceCollection { relocateViewer() }
        }
        .onDisappear {
            if let sourceCollection { model.session.uploads.cancelThumbnailPolling(owner: sourceCollection) }
            dismissWindow(id: InfoPanelScene.id)
        }
        .task {
            if let collection = sourceCollection { model.ensureCollectionLoaded(collection) }
            if selectedSpace == .shared { model.ensureCollectionLoaded(.library(.shared)) }
            if selectedSpace == .personal && selectedDestination == .recentlyAdded { model.ensureCollectionLoaded(.recentlyAdded) }
            guard selectedDestination == .albums || !albumPresentation.pinnedCollections.isEmpty else { return }
            model.ensureAlbumsLoaded()
            if let collection = openedAlbum { model.ensureCollectionLoaded(collection) }
        }
        .onChange(of: timelineVerified) { _, verified in
            viewer?.updateAllowNetwork(verified)
            updateTimelineSectionLoadSource()
        }
        .onChange(of: model.retryRevision) { _, _ in
            viewer?.retry()
        }
        .onChange(of: model.metadataInvalidationRevision) { _, revision in
            guard revision > 0 else { return }
            libraryFilter.clear()
            mapFilterOpenGeneration &+= 1
            openedMapFilter = nil
            relocateViewer()
            mapModel.invalidateMetadata(restart: selectedDestination == .map)
            infoPanel.clearBrowserContext()
            updateInfoPanelContext()
        }
        .onChange(of: model.albumMembershipRevision) { _, _ in
            guard sourceCollection?.albumID == model.changedAlbumID else { return }
            libraryFilter.clear()
            relocateViewer()
        }
        .onChange(of: model.mapFilterInvalidationRevision) { _, _ in
            guard model.invalidatedMapFilter == openedMapFilter else { return }
            mapFilterOpenGeneration &+= 1
            openedMapFilter = nil
            relocateViewer()
            infoPanel.clearBrowserContext()
            updateInfoPanelContext()
        }
        .onChange(of: viewerSnapshotRevision) { _, revision in
            if let viewer, viewer.snapshotRevision != revision { relocateViewer() }
        }
        .onChange(of: snapshotRevision) { _, _ in
            if viewer?.isAwaitingIndex == true { relocateViewer() } else { catchUpViewer() }
            updateInfoPanelContext()
            updateTimelineSectionLoadSource()
        }
        .onChange(of: model.presentationNamespace) { _, _ in
            indexEntries = [:]
            configureAlbumPresentation()
        }
        .onChange(of: albumPresentation.pinnedCollections) { _, _ in
            if !albumPresentation.pinnedCollections.isEmpty { model.ensureAlbumsLoaded() }
            synchronizeAlbumSelection()
        }
        .onChange(of: model.albums) { _, albums in
            validateOpenedAlbum(in: albums)
        }
        .onChange(of: model.albumsVerified) { _, _ in
            validateOpenedAlbum(in: model.albums)
        }
        .alert(
            model.pendingFavoriteConfirmation?.title ?? "",
            isPresented: Binding(
                get: { model.pendingFavoriteConfirmation != nil },
                set: { if !$0 { model.cancelBrowserFavorite() } }
            ),
            presenting: model.pendingFavoriteConfirmation
        ) { confirmation in
            Button(confirmation.actionButtonTitle) {
                model.confirmBrowserFavorite()
            }
            Button("Cancel", role: .cancel) {
                model.cancelBrowserFavorite()
            }
        }
        .sheet(item: $personEdit) { request in
            PersonEditView(request: request, people: indexEntries[.person] ?? [], repository: model.repository,
                           activity: model.activity) {
                peopleEditRevision &+= 1
            }
            .focusRingsOnlyForKeyboardNavigation()
        }
        .sheet(item: Bindable(model).albumOperation) { operation in
            AlbumOperationView(model: model, operation: operation)
        }
        .sheet(item: Bindable(model).itemDeletion) { deletion in
            ItemDeletionView(model: model, deletion: deletion)
        }
        .sheet(isPresented: Binding(
            get: { model.thumbnailRotationProgress != nil },
            set: { if !$0 { model.dismissThumbnailRotation() } }
        )) {
            ThumbnailRotationProgressView(model: model).focusRingsOnlyForKeyboardNavigation()
        }
    }

    private func updateTimelineSectionLoadSource() {
        timelineSectionLoad.configure(library: model, filter: libraryFilter)
        timelineSectionLoad.refreshAvailability()
    }

    private var detail: some View {
        GeometryReader { geometry in
            let topInset = max(chrome.top, geometry.safeAreaInsets.top)
            ZStack(alignment: .topLeading) {
                if selectedSpace == .shared && selectedDestination != .albums && model.sharedSpaceUnavailable {
                    ContentUnavailableView("No Access to Shared Space", systemImage: "person.2.slash",
                                           description: Text("Your account doesn't have permission to use Shared Space. Ask the NAS administrator if you need it."))
                        .detailPlaceholder(topInset: topInset)
                } else if selectedSpace == .shared && selectedDestination == .recentlyAdded {
                    ContentUnavailableView("Unavailable in Shared Space", systemImage: "photo.on.rectangle")
                        .detailPlaceholder(topInset: topInset)
                } else if selectedDestination == .personalLibrary && showsFolders {
                    folderDetail(topInset: topInset)
                        .allowsHitTesting(viewer == nil)
                        .ignoresSafeArea(.container, edges: .top)
                } else if let collection = selectedCollection {
                    LibraryBrowserView(collection: collection,
                                       restorationAnchor: collection.isSessionDerived
                                           ? nil : navigation.timelineAnchor(for: collection),
                                       bridge: browserBridge,
                                       pinnedAlbumIDs: albumPresentation.pinnedIDs,
                                       contentTopInset: topInset,
                                       onOpenPhoto: openPhoto,
                                       onRestorationAnchorChanged: { anchor in
                                           guard !collection.isSessionDerived else { return }
                                           navigation.setTimelineAnchor(anchor, for: collection)
                                       },
                                       onBrowseFolders: selectedDestination == .personalLibrary ? { showsFolders = true } : nil)
                        .id(collection)
                        .allowsHitTesting(viewer == nil)
                        .ignoresSafeArea(.container, edges: .top)
                } else if let kind = selectedDestination.indexKind {
                    indexDetail(kind, topInset: topInset)
                        .allowsHitTesting(viewer == nil)
                        .ignoresSafeArea(.container, edges: .top)
                } else if selectedDestination == .map {
                    MapBrowserView(model: mapModel, contentTopInset: topInset, space: selectedSpace,
                                   onOpenPhoto: { openMapGroup([$0]) },
                                   onOpenGroup: openMapGroup)
                        .allowsHitTesting(viewer == nil)
                        .ignoresSafeArea(.container, edges: .top)
                } else {
                    AlbumsOverviewView(onOpenAlbum: openAlbum, presentation: albumPresentation, contentTopInset: topInset)
                        .allowsHitTesting(viewer == nil)
                        .ignoresSafeArea(.container, edges: .top)
                }

                if let viewer {
                    PhotoViewerView(viewer: viewer,
                                    pinnedAlbumIDs: albumPresentation.pinnedIDs,
                                    toolbarInset: topInset,
                                    reduceMotion: reduceMotion,
                                    pixelInterpolation: preferences.pixelInterpolation,
                                    videoMuted: preferences.videoMuted,
                                    showsFilmstrip: preferences.showsFilmstrip,
                                    cropsThumbnailsToSquare: preferences.cropsThumbnailsToSquare,
                                    showsHistogram: preferences.showsHistogram,
                                    showsHighlightPeaking: preferences.showsHighlightPeaking,
                                    showsFocusEdges: preferences.showsFocusEdges,
                                    onVideoMuteChanged: { preferences.videoMuted = $0 },
                                    onSelectionChanged: followViewer,
                                    onClose: closeViewer,
                                    onInteractiveDismiss: closeViewer)
                        .ignoresSafeArea(.container, edges: .top)
                }

                if dragOverviewNonce != nil {
                    AlbumsOverviewView(onOpenAlbum: { _ in }, presentation: albumPresentation, contentTopInset: topInset)
                        .ignoresSafeArea(.container, edges: .top)
                }

                Rectangle()
                    .fill(.regularMaterial)
                    .frame(maxWidth: .infinity)
                    .frame(height: topInset)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)

                WindowChromeMetricsReader { chrome = $0 }
                    .allowsHitTesting(false)

                // Opens the filter while its toolbar button is in the overflow menu.
                Color.clear
                    .frame(width: 1, height: topInset)
                    .modifier(LibraryFilterPopover(atToolbarButton: false))
                    .padding(.trailing, 24)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
        }
    }

    private struct IndexLoadKey: Hashable {
        let namespace: String?
        let kind: CollectionIndexKind?
        let resetRevision: UInt64
        let retryRevision: Int
        let editRevision: UInt64
        let refreshRevision: UInt64
    }

    private func loadIndex() async {
        guard let kind = selectedDestination.indexKind, let repository = model.repository else { return }
        if let restored = openedIndexEntryIDs[kind] { model.ensureCollectionLoaded(kind.collection(restored, space: selectedSpace)) }
        indexErrors[kind] = nil
        for await event in await repository.collectionIndex(kind, space: selectedSpace) {
            guard !Task.isCancelled else { return }
            switch event {
            case .value(let list, let verified):
                indexEntries[kind] = list
                if verified, let id = openedIndexEntryIDs[kind], !list.contains(where: { $0.id == id }) {
                    openedIndexEntryIDs[kind] = nil
                }
            case .failure(let error): indexErrors[kind] = error.localizedDescription
            }
        }
    }

    private func openIndexEntry(_ entry: CollectionIndexEntry, kind: CollectionIndexKind) {
        openedIndexEntryIDs[kind] = entry.id
        model.ensureCollectionLoaded(kind.collection(entry.id, space: selectedSpace))
        updateBackHandler(); updateInfoPanelContext()
    }

    private func closeIndexEntry() {
        guard let kind = selectedDestination.indexKind else { return }
        openedIndexEntryIDs[kind] = nil
        updateBackHandler(); updateInfoPanelContext()
    }

    /// The opened person, subject or tag of the current destination.
    private var openedIndexEntryID: Int64? {
        selectedDestination.indexKind.flatMap { openedIndexEntryIDs[$0] }
    }

    @ViewBuilder private func indexDetail(_ kind: CollectionIndexKind, topInset: CGFloat) -> some View {
        let style = IndexOverviewStyle(kind)
        if let entries = indexEntries[kind], entries.isEmpty {
            ContentUnavailableView {
                Label("No \(style.title)", systemImage: style.symbol)
            } description: {
                if let error = indexErrors[kind] { Text(error).textSelection(.enabled) }
            }
            .detailPlaceholder(topInset: topInset)
        } else if let entries = indexEntries[kind] {
            ScrollView {
                if let error = indexErrors[kind] { Text(error).font(.caption).foregroundStyle(.secondary) }
                VStack {
                    LazyCardGrid(count: preferences.itemsPerRow) {
                        ForEach(entries) { entry in
                            Button { openIndexEntry(entry, kind: kind) } label: {
                                CollectionCard(title: entry.name.isEmpty ? "Unnamed" : entry.name, detail: entry.itemCount == 1 ? "1 item" : "\(entry.itemCount) items",
                                               coverSpacing: 6, textSpacing: 6) {
                                    AlbumCoverView(thumbnail: entry.thumbnail, repository: model.repository, collection: PhotoCollectionDescriptor.library(selectedSpace), placeholderSymbol: style.coverSymbol)
                                }
                            }.buttonStyle(.plain)
                            .contextMenu {
                                if kind == .person {
                                    Button("Rename…") { personEdit = PersonEditRequest(person: entry, space: selectedSpace) }
                                }
                            }
                        }
                    }
                }
            }.contentMargins(.top, topInset + 24).contentMargins(.horizontal, 24)
        } else if let error = indexErrors[kind] {
            ContentUnavailableView { Label("\(style.title) unavailable", systemImage: style.symbol) } description: { Text(error).textSelection(.enabled) } actions: { Button("Try Again") { Task { await model.reload() } } }
                .detailPlaceholder(topInset: topInset)
        } else {
            ProgressView("Loading \(style.title.lowercased())…")
                .detailPlaceholder(topInset: topInset)
        }
    }

    private struct FolderLoadKey: Hashable {
        let namespace: String?
        let active: Bool
        let id: Int64
        let resetRevision: UInt64
        let retryRevision: Int
        let refreshRevision: UInt64
    }

    private func loadFolder() async {
        guard selectedDestination == .personalLibrary, showsFolders, let repository = model.repository else { return }
        let id = folderPath.last ?? 0
        if folderDirectoryRequest != id { folderDirectory = nil }
        folderDirectoryVerified = false
        folderDirectoryRequest = id; folderError = nil
        let started = ContinuousClock.now
        for await event in await repository.folderDirectory(id: id, space: selectedSpace) {
            guard !Task.isCancelled, id == (folderPath.last ?? 0) else { return }
            switch event {
            case .value(let directory, let verified):
                SynologyDiagnostics.folders.info("directory folder=\(id, privacy: .public) children=\(directory.children.count, privacy: .public) verified=\(verified, privacy: .public) elapsed=\(String(describing: ContinuousClock.now - started), privacy: .public)")
                folderDirectory = directory
                folderDirectoryVerified = verified
                if verified { model.noteUnreadableFolderDetails(in: directory, space: selectedSpace) }
                model.ensureCollectionLoaded(PhotoCollectionDescriptor.folder(directory.folder.id, space: selectedSpace))
            case .failure(let message):
                SynologyDiagnostics.folders.error("directory folder=\(id, privacy: .public) error=\(message.logSummary, privacy: .public)")
                folderError = message.localizedDescription
            }
        }
    }

    private func folderBack() {
        guard !folderPath.isEmpty else { return }
        folderPath.removeLast()
    }

    @ViewBuilder private func folderDetail(topInset: CGFloat) -> some View {
        if let directory = folderDirectory, folderDirectoryRequest == (folderPath.last ?? 0), let collection = selectedCollection {
            LibraryBrowserView(collection: collection,
                restorationAnchor: collection.isSessionDerived ? nil : navigation.timelineAnchor(for: collection),
                bridge: browserBridge, pinnedAlbumIDs: albumPresentation.pinnedIDs, contentTopInset: topInset,
                hidesEmptyCollectionState: !directory.children.isEmpty,
                customHeader: folderHeader(directory.children),
                uploadFolderName: directory.folder.displayName,
                onOpenPhoto: openPhoto,
                onRestorationAnchorChanged: { anchor in
                    guard !collection.isSessionDerived else { return }
                    navigation.setTimelineAnchor(anchor, for: collection)
                }).id(collection)
            .overlay(alignment: .top) {
                // Below the toolbar, which the browser scrolls under.
                if let folderError {
                    Text(folderError).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, topInset + 6)
                }
            }
        } else if let folderError {
            ContentUnavailableView { Label("Folders unavailable", systemImage: "folder.badge.questionmark") } description: { Text(folderError).textSelection(.enabled) } actions: { Button("Try Again") { Task { await model.reload() } } }
                .detailPlaceholder(topInset: topInset)
        } else {
            ProgressView("Loading folders…")
                .detailPlaceholder(topInset: topInset)
        }
    }

    private func folderHeader(_ children: [FolderSummary]) -> BrowserHeaderConfiguration? {
        guard !children.isEmpty else { return nil }
        let count = preferences.itemsPerRow
        return BrowserHeaderConfiguration(identity: AnyHashable(FolderHeaderIdentity(children: children, count: count, refreshRevision: model.folderRefreshRevision, verified: folderDirectoryVerified)), height: { width in
            let cardWidth = CardGrid.cardWidth(width: width, count: count)
            let rows = (children.count + count - 1) / count
            return 2 * CardGrid.padding + CGFloat(rows) * (cardWidth + 26) + CGFloat(rows - 1) * CardGrid.spacing
        }, content: { repository, _ in
            AnyView(LazyCardGrid(count: count) {
                ForEach(children) { child in
                    Button {
                        folderPath.append(child.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            FolderCoverView(folder: child, repository: repository, space: selectedSpace, verified: folderDirectoryVerified, refreshRevision: model.folderRefreshRevision)
                            Text(child.displayName).font(.headline).lineLimit(1).frame(height: 20, alignment: .top)
                        }
                    }.buttonStyle(.plain)
                }
            }.padding(CardGrid.padding).frame(maxWidth: .infinity, alignment: .topLeading))
        })
    }

    private struct FolderHeaderIdentity: Hashable {
        let children: [FolderSummary]
        let count: Int
        let refreshRevision: UInt64
        let verified: Bool
    }

    private func configureAlbumPresentation() {
        guard let namespace = model.presentationNamespace else { return }
        albumPresentation.configure(namespace: namespace)
        if !albumPresentation.pinnedCollections.isEmpty { model.ensureAlbumsLoaded() }
        validateOpenedAlbum(in: model.albums)
        synchronizeAlbumSelection()
    }

    private func showAlbumsOverviewForDrag(_ nonce: String) {
        guard sourceCollection != nil, dragOverviewNonce != nonce,
              let namespace = model.repository?.namespace else { return }
        guard model.session.drags.selections.observeEnd(nonce, namespace: namespace, action: {
            if dragOverviewNonce == nonce { dragOverviewNonce = nil }
        }) else { return }
        dragOverviewNonce = nonce
        model.ensureAlbumsLoaded()
    }

    /// A destination row. Clicking it while selected returns the destination to its top level.
    private func sidebarRow(_ title: String, systemImage: String,
                            _ destination: LibraryDestination) -> some View {
        let selection = SidebarSelection.destination(destination)
        return Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .tag(selection)
            .onSidebarReselect(isSelected: { sidebarSelection == selection }) { select(selection) }
    }

    /// Selecting the current row again closes the viewer and returns to the destination's top level.
    private func select(_ selection: SidebarSelection) {
        guard selection != sidebarSelection else {
            closingViewer { returnToRoot(selection) }
            return
        }
        closingViewer { finishSelection(selection) }
    }

    /// Returns the selected destination to its overview or root folder. A pinned album, Favorites
    /// and Recently Added have no nested level.
    private func returnToRoot(_ selection: SidebarSelection) {
        guard selection == sidebarSelection, case .destination(let destination) = selection else { return }
        if destination == .map {
            closeMapFilter()
            return
        }
        guard navigation.resetToRoot(destination) else { return }
        if destination == .albums { synchronizeAlbumSelection() }
        updateBackHandler()
        updateInfoPanelContext()
    }

    /// Runs `next` after closing the viewer, or at once when none is open.
    private func closingViewer(then next: @escaping () -> Void) {
        guard let active = viewer else { next(); return }
        guard active.close() else { return }
        active.canvasController.collapse(to: nil, reduceMotion: reduceMotion) {
            if viewer === active { viewer = nil }
            lastViewerFollowSelection = nil
            model.setActiveViewer(nil)
            infoPanel.updateViewer(active: false, item: nil)
            next()
        }
    }

    /// Opens a place from the Info panel: switches to its space and the Places destination.
    private func openPlace(_ id: Int64, space: PhotoSpace) {
        closingViewer {
            if selectedSpace != space { selectedSpace = space }
            openedIndexEntryIDs[.place] = id
            model.ensureCollectionLoaded(.place(id, space: space))
            if sidebarSelection != .destination(.places) { finishSelection(.destination(.places)) }
            updateBackHandler(); updateInfoPanelContext()
        }
    }

    private func finishSelection(_ requested: SidebarSelection) {
        // Returning to Albums from another destination restores its last open route.
        let selection: SidebarSelection
        if requested == .destination(.albums), selectedDestination != .albums,
           let id = openedAlbum, albumPresentation.pinnedCollections.contains(id) {
            selection = .album(id)
        } else {
            selection = requested
        }
        let returningToAlbums = selectedDestination != .albums
        sidebarSelection = selection
        switch selection {
        case .album(let id):
            openedAlbum = id
            model.ensureAlbumsLoaded()
            model.ensureCollectionLoaded(id)
        case .destination(.recentlyAdded):
            if selectedSpace == .personal { model.ensureCollectionLoaded(.recentlyAdded) }
        case .destination(.albums):
            if returningToAlbums, let id = openedAlbum {
                model.ensureCollectionLoaded(id)
            } else {
                openedAlbum = nil
            }
            model.ensureAlbumsLoaded()
        case .destination:
            break
        }
        updateInfoPanelContext()
    }

    private func synchronizeAlbumSelection() {
        guard selectedDestination == .albums else { return }
        let selection: SidebarSelection = openedAlbum.flatMap {
            albumPresentation.pinnedCollections.contains($0) ? .album($0) : nil
        } ?? .destination(.albums)
        sidebarSelection = selection
    }

    private func validateOpenedAlbum(in albums: [AlbumSummary]) {
        albumPresentation.reconcile(albums, verified: model.albumsVerified)
        guard navigation.clearOpenedAlbumIfMissing(
            in: albums, verified: model.albumsVerified
        ) else { return }
        openedAlbum = nil
        synchronizeAlbumSelection()
        updateInfoPanelContext()
    }

    private func openAlbum(_ album: AlbumSummary) {
        guard let collection = album.collection else { return }
        openedAlbum = collection
        synchronizeAlbumSelection()
        model.ensureCollectionLoaded(collection)
        updateBackHandler()
        updateInfoPanelContext()
    }

    private func closeAlbum() {
        openedAlbum = nil
        synchronizeAlbumSelection()
        updateBackHandler()
        updateInfoPanelContext()
    }

    /// Opens a map pin or cluster in the filtered timeline. The filter is session-only
    /// and is never persisted for restoration.
    private func openMapGroup(_ memberIDs: [Int64]) {
        guard let selection = mapModel.filterSelection(for: memberIDs) else { return }
        mapFilterOpenGeneration &+= 1
        let generation = mapFilterOpenGeneration
        Task { @MainActor in
            if let previous = openedMapFilter {
                openedMapFilter = nil
                await model.closeMapFilter(previous)
            }
            guard mapFilterOpenGeneration == generation else { return }
            guard let descriptor = await model.openMapFilter(
                itemIDs: selection.ids, locationRevision: selection.revision
            ) else { return }
            guard mapFilterOpenGeneration == generation else {
                await model.closeMapFilter(descriptor)
                return
            }
            openedMapFilter = descriptor
            updateBackHandler()
            updateInfoPanelContext()
        }
    }

    private func closeMapFilter() {
        mapFilterOpenGeneration &+= 1
        guard let collection = openedMapFilter else { return }
        openedMapFilter = nil
        updateBackHandler()
        updateInfoPanelContext()
        Task { await model.closeMapFilter(collection) }
    }

    private func updateInfoPanelContext() {
        guard let collection = selectedCollection else {
            infoPanel.clearBrowserContext()
            return
        }
        infoPanel.updateBrowserContext(
            repository: model.repository,
            snapshot: model.snapshot(for: collection),
            collection: collection,
            selection: model.selectionState(for: collection).selection.indexes)
    }

    private func openPhoto(_ request: PhotoViewerOpenRequest) {
        guard viewer == nil, let repository = model.repository,
              let collection = selectedCollection,
              let snapshot = model.snapshot(for: collection) else { return }
        viewer = PhotoViewerPresentation(repository: repository, collection: collection,
                                         index: LibraryIndex(snapshot: snapshot),
                                         request: request, thumbnailSize: preferences.thumbnailSize,
                                         imageQuality: preferences.viewerImageQuality,
                                         rawImageQuality: preferences.viewerRAWImageQuality,
                                         videoQuality: preferences.videoQuality,
                                         isIncoming: model.capabilities(for: collection).isIncoming,
                                         activity: model.activity,
                                         allowNetwork: model.timelineVerified(for: collection),
                                         snapshotRevision: model.viewerSnapshotRevision(for: collection))
        viewer?.registrationRevision = model.snapshotRevision(for: collection)
        viewerSource = sourceCollection
        lastViewerFollowSelection = nil
        model.setActiveViewer(viewer)
        model.installViewerCloseHandler(closeViewer)
        updateBackHandler()
        infoPanel.updateViewer(active: true, item: request.seed.item)
        let panel = infoPanel
        viewer?.onInfoItemChanged = { [weak panel] item in
            panel?.updateViewer(active: true, item: item)
        }
        viewer?.canvasController.requestKeyboardFocus()
    }

    /// Moves the open viewer to the collection's current index, or waits for it while it reloads.
    /// The collection can be a rebuilt filter or stacked view of the same source. A viewer whose source
    /// is no longer shown stops with a message.
    private func relocateViewer() {
        guard let viewer, !viewer.isClosing else { return }
        guard let collection = selectedCollection, viewerSource == sourceCollection else { viewer.invalidateForNewIndex(); return }
        guard let snapshot = model.snapshot(for: collection) else { viewer.awaitNewIndex(); return }
        viewer.relocate(in: LibraryIndex(snapshot: snapshot), of: collection, source: sourceCollection ?? collection,
                        snapshotRevision: model.viewerSnapshotRevision(for: collection),
                        allowNetwork: model.timelineVerified(for: collection))
        viewer.registrationRevision = model.snapshotRevision(for: collection)
    }

    private func catchUpViewer() {
        guard let viewer, viewer.collection == selectedCollection, let snapshot = model.snapshot(for: viewer.collection) else { return }
        viewer.catchUp(with: snapshot, source: sourceCollection ?? viewer.collection,
                       registrationRevision: model.snapshotRevision(for: viewer.collection))
    }

    private func closeViewer() {
        guard let active = viewer else { return }
        let request = revealRequest(for: active, selectOnCompletion: true)
        guard active.close() else { return }
        let finish: (CGRect?) -> Void = { target in
            active.canvasController.collapse(to: target, reduceMotion: reduceMotion) {
                if viewer === active { viewer = nil }
                lastViewerFollowSelection = nil
                model.setActiveViewer(nil)
                updateBackHandler()
                infoPanel.updateViewer(active: false, item: nil)
                browserBridge.focusTimeline()
            }
        }
        if let request { browserBridge.reveal(request, completion: finish) }
        else { finish(nil) }
    }

    private func updateBackHandler() {
        if viewer != nil {
            model.installBackHandler(closeViewer)
        } else if selectedDestination == .personalLibrary && showsFolders && !folderPath.isEmpty {
            model.installBackHandler(folderBack)
        } else if openedIndexEntryID != nil {
            model.installBackHandler(closeIndexEntry)
        } else if isAlbumBrowser {
            model.installBackHandler(closeAlbum)
        } else if isMapFilterBrowser {
            model.installBackHandler(closeMapFilter)
        } else {
            model.installBackHandler(nil)
        }
    }

    private func followViewer(_ state: PhotoViewerState) {
        model.updateViewerCommands()
        catchUpViewer()
        guard let active = viewer, !active.isClosing,
              state.selection != lastViewerFollowSelection,
              let request = revealRequest(for: active) else { return }
        lastViewerFollowSelection = state.selection
        browserBridge.reveal(request)
    }

    private func revealRequest(for active: PhotoViewerPresentation,
                               selectOnCompletion: Bool = false) -> BrowserRevealRequest? {
        guard let state = active.state, let item = state.item else { return nil }
        return BrowserRevealRequest(itemID: item.id, dayID: (sourceCollection ?? active.collection).membershipDayID(for: item),
                                    sectionOffsetHint: active.sectionOffsetHint(for: state.desiredLocation),
                                    selectOnCompletion: selectOnCompletion)
    }

    /// The single leading back button: closes the viewer, goes up a folder, or leaves the opened collection.
    private var toolbarBackAction: (String, () -> Void)? {
        if viewer != nil { return ("Back to Library", closeViewer) }
        if selectedDestination == .personalLibrary && showsFolders && !folderPath.isEmpty {
            return ("Back to Parent Folder", folderBack)
        }
        return collectionBackAction
    }

    private var shellToolbar: some View {
        ShellToolbar(navigation: navigation, viewer: viewer, selectedCollection: selectedCollection,
                     showsCardGrid: showsCardGrid, title: shellToolbarTitle,
                     backLabel: toolbarBackAction?.0, back: { toolbarBackAction?.1() })
            .equatable()
    }

    /// The principal toolbar title outside the viewer.
    private var shellToolbarTitle: ShellToolbarTitle {
        guard viewer == nil, selectedCollection != nil else { return .none }
        if selectedDestination == .personalLibrary && showsFolders {
            return .text(folderDirectory?.folder.displayName ?? "Folders")
        }
        if let kind = selectedDestination.indexKind {
            return .text(indexEntries[kind]?.first(where: { $0.id == openedIndexEntryID })?.name ?? IndexOverviewStyle(kind).singular)
        }
        if isAlbumBrowser { return .album(sourceCollection.flatMap { model.albumName(for: $0) } ?? "Album") }
        if isMapFilterBrowser, let sourceCollection { return .mapFilter(sourceCollection) }
        if libraryFilter.isActive && libraryFilter.hasCriteria { return .filterStatus }
        return .none
    }

    /// Whether the current destination lists cards (albums, people, subjects, tags, folders) sized by the thumbnail slider.
    private var showsCardGrid: Bool {
        selectedDestination == .albums || selectedDestination.indexKind != nil
            || (selectedDestination == .personalLibrary && showsFolders)
    }

    private var collectionBackAction: (String, () -> Void)? {
        if let kind = selectedDestination.indexKind, openedIndexEntryID != nil {
            return ("Back to \(IndexOverviewStyle(kind).title)", closeIndexEntry)
        }
        if isAlbumBrowser { return ("Back to Albums", closeAlbum) }
        if isMapFilterBrowser { return ("Back to Map", closeMapFilter) }
        return nil
    }

}

/// Presentation for the People, Subjects, Tags and Places overviews.
private struct IndexOverviewStyle {
    let title: String
    let singular: String
    let symbol: String
    let coverSymbol: String

    init(_ kind: CollectionIndexKind) {
        switch kind {
        case .person: (title, singular, symbol, coverSymbol) = ("People", "Person", "person.2", "person.crop.square")
        case .subject: (title, singular, symbol, coverSymbol) = ("Subjects", "Subject", "square.grid.2x2", "square.grid.2x2")
        case .tag: (title, singular, symbol, coverSymbol) = ("Tags", "Tag", "tag", "tag")
        case .place: (title, singular, symbol, coverSymbol) = ("Places", "Place", "mappin.and.ellipse", "mappin.and.ellipse")
        }
    }
}
