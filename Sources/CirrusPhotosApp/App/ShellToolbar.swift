import PhotoCache
import SwiftUI
import SynologyAPI

/// What the principal toolbar item shows outside the viewer.
enum ShellToolbarTitle: Equatable {
    case none
    case text(String)
    /// Album names truncate in the middle.
    case album(String)
    case mapFilter(PhotoCollectionDescriptor)
    case filterStatus
}

/// The main window toolbar. The shell re-renders on every metadata change, and rebuilding the
/// toolbar resets the tooltip under the pointer. This view is applied with `.equatable()`, so it
/// re-renders only when its own inputs or observed state change.
///
/// Every item and spacer is always present with one stable id, and items that do not apply to
/// the current state are hidden rather than removed, so opening or closing a viewer or
/// collection keeps the same item set and the toolbar does not rebuild its layout.
struct ShellToolbar: View, @MainActor Equatable {
    @Environment(LibraryModel.self) private var model
    @EnvironmentObject private var preferences: AppPreferences
    @ObservedObject var navigation: NavigationModel
    let viewer: PhotoViewerPresentation?
    /// The collection the browser shows; ignored while a viewer is open.
    let selectedCollection: PhotoCollectionDescriptor?
    let showsCardGrid: Bool
    let title: ShellToolbarTitle
    let backLabel: String?
    /// Resolves the current back action when called, so it is not compared.
    let back: () -> Void
    @State private var viewerShowsVideo = false
    @State private var activityDisplay = ActivityToolbarDisplayStore()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.navigation === rhs.navigation && lhs.viewer === rhs.viewer
            && lhs.selectedCollection == rhs.selectedCollection && lhs.showsCardGrid == rhs.showsCardGrid
            && lhs.title == rhs.title && lhs.backLabel == rhs.backLabel
    }

    var body: some View {
        ZStack {
            ActivityToolbarDisplayReader(activity: model.activity, store: activityDisplay)
            if let viewer {
                ViewerMediaObserver(viewer: viewer) { viewerShowsVideo = $0 }
            }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .toolbar(id: "main") { content.customizationBehavior(.disabled) }
    }

    private var inViewer: Bool { viewer != nil }
    private var collection: PhotoCollectionDescriptor? { inViewer ? nil : selectedCollection }
    private var isVideo: Bool { inViewer && viewerShowsVideo }

    @ToolbarContentBuilder
    private var content: some CustomizableToolbarContent {
        leadingItems
        browserViewItems
        titleItem
        overlayItems
        primaryItems
        ToolbarItem(id: "activity", placement: .primaryAction) {
            ActivityToolbarItem(activity: model.activity, store: activityDisplay)
        }
    }

    @ToolbarContentBuilder
    private var leadingItems: some CustomizableToolbarContent {
        let showsSpace = !inViewer && navigation.selectedDestination != .albums

        ToolbarItem(id: "back", placement: .navigation) {
            let label = backLabel ?? "Back"
            Button(action: back) {
                Image(systemName: "chevron.left")
                    .frame(width: ToolbarMetrics.controlHeight, height: ToolbarMetrics.controlHeight)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .accessibilityLabel(label)
            .help(label)
        }
        .sharedBackgroundVisibility(.hidden)
        .hidden(backLabel == nil)
        ToolbarItem(id: "space", placement: .navigation) {
            Picker("Space", selection: $navigation.selectedSpace) {
                Text("Personal Space").tag(PhotoSpace.personal)
                Text("Shared Space").tag(PhotoSpace.shared)
            }
            .pickerStyle(.menu)
            .fixedSize()
        }
        .hidden(!showsSpace)
        ToolbarSpacer(.fixed, placement: .navigation)
            .hidden(!showsSpace)
        ToolbarItem(id: "zoom", placement: .navigation) {
            if let viewer { ViewerZoomControl(viewer: viewer) }
        }
        .hidden(!inViewer || isVideo)
    }

    /// Separate items, one tooltip each; adjacent items share one glass background.
    @ToolbarContentBuilder
    private var browserViewItems: some CustomizableToolbarContent {
        let showsFolderToggle = !inViewer && navigation.selectedDestination == .personalLibrary &&
            !(navigation.selectedSpace == .shared && model.sharedSpaceUnavailable)
        let showsDayGrouping = collection != nil

        ToolbarItem(id: "folders", placement: .navigation) {
            let showsFolders = navigation.showsFolders
            let title = showsFolders ? "Show Timeline" : "Browse Folders"
            ToolbarButton(title: title, systemImage: showsFolders ? "photo.on.rectangle" : "folder",
                          help: title) { [navigation] in navigation.showsFolders.toggle() }
                .equatable()
        }
        .hidden(!showsFolderToggle)
        ToolbarItem(id: "dayGrouping", placement: .navigation) {
            BrowserDayGroupingControl(preferences: preferences)
        }
        .hidden(!showsDayGrouping)
        ToolbarItem(id: "stacking", placement: .navigation) {
            BrowserStackingControl(preferences: preferences)
        }
        .hidden(collection == nil || preferences.stackingCandidates == .off)
        ToolbarSpacer(.fixed, placement: .navigation)
            .hidden(!showsFolderToggle && !showsDayGrouping)
        ToolbarItem(id: "size", placement: .navigation) {
            LibrarySizeControl(value: $preferences.itemsPerRow)
        }
        .hidden(inViewer || (collection == nil && !showsCardGrid))
        ToolbarItem(id: "shape", placement: .navigation) {
            BrowserThumbnailShapeControl(preferences: preferences)
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(collection == nil)
    }

    /// The principal item keeps the viewer title's width range in every state, so the flexible
    /// space around it does not change when a viewer opens or closes.
    @ToolbarContentBuilder
    private var titleItem: some CustomizableToolbarContent {
        ToolbarItem(id: "title", placement: .principal) {
            ShellToolbarTitleView(viewer: viewer, title: title)
                .frame(minWidth: 100, idealWidth: 270, maxWidth: 360)
        }
        .sharedBackgroundVisibility(.hidden)
    }

    @ToolbarContentBuilder
    private var overlayItems: some CustomizableToolbarContent {
        let showsOverlays = inViewer && preferences.showsViewerToolbarTools

        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItem(id: "filmstrip", placement: .primaryAction) {
            ViewerOverlayButton(isOn: preferences.showsFilmstrip, name: "Filmstrip",
                                offSymbol: "film", onSymbol: "film.fill") { [preferences] in
                preferences.showsFilmstrip.toggle()
            }
        }
        .hidden(!showsOverlays)
        ToolbarItem(id: "histogram", placement: .primaryAction) {
            ViewerOverlayButton(isOn: preferences.showsHistogram, name: "Histogram",
                                offSymbol: "chart.bar", onSymbol: "chart.bar.fill") { [preferences] in
                preferences.showsHistogram.toggle()
            }
        }
        .hidden(!showsOverlays)
        ToolbarItem(id: "peaking", placement: .primaryAction) {
            ViewerOverlayButton(isOn: preferences.showsHighlightPeaking, name: "Highlight Peaking",
                                offSymbol: "circle.lefthalf.striped.horizontal",
                                onSymbol: "circle.lefthalf.striped.horizontal.inverse") { [preferences] in
                preferences.showsHighlightPeaking.toggle()
            }
        }
        .hidden(!showsOverlays)
        ToolbarItem(id: "focusEdges", placement: .primaryAction) {
            ViewerOverlayButton(isOn: preferences.showsFocusEdges, name: "Focus Edges",
                                offSymbol: "scope", onSymbol: "dot.scope") { [preferences] in
                preferences.showsFocusEdges.toggle()
            }
        }
        .hidden(!showsOverlays)
        ToolbarSpacer(.fixed, placement: .primaryAction)
            .hidden(!showsOverlays)
    }

    @ToolbarContentBuilder
    private var primaryItems: some CustomizableToolbarContent {
        let showsInfo = inViewer || collection != nil
        let muteLabel = preferences.videoMuted ? "Unmute Video" : "Mute Video"

        ToolbarItem(id: "filter", placement: .primaryAction) {
            LibraryFilterToolbarControl()
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(collection == nil)
        ToolbarItem(id: "mute", placement: .primaryAction) {
            ToolbarButton(title: muteLabel,
                          systemImage: preferences.videoMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                          help: muteLabel) { [preferences] in preferences.videoMuted.toggle() }
                .equatable()
        }
        .hidden(!isVideo)
        ToolbarItem(id: "rotate", placement: .primaryAction) {
            if let viewer {
                ViewerRotationControls(viewer: viewer)
                    .frame(height: ToolbarMetrics.controlHeight)
            } else {
                BrowserRotationControls(model: model)
                    .frame(height: ToolbarMetrics.controlHeight)
            }
        }
        .hidden(inViewer ? isVideo : collection == nil)
        ToolbarItem(id: "favorite", placement: .primaryAction) {
            if let viewer {
                ViewerFavoriteControl(viewer: viewer)
                    .frame(height: ToolbarMetrics.controlHeight)
            } else if let collection {
                BrowserFavoriteControl(model: model, collection: collection)
                    .frame(height: ToolbarMetrics.controlHeight)
            }
        }
        .hidden(!inViewer && collection == nil)
        ToolbarItem(id: "newAlbum", placement: .primaryAction) {
            NewAlbumToolbarControl(model: model)
        }
        .hidden(inViewer || collection != nil || navigation.selectedDestination != .albums)
        ToolbarItem(id: "info", placement: .primaryAction) {
            InfoPanelToolbarControl()
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(!showsInfo)
        ToolbarSpacer(.fixed, placement: .primaryAction)
            .hidden(!showsInfo)
    }
}

/// Reports whether the viewer shows a video. The shell holds the viewer without observing it.
private struct ViewerMediaObserver: View {
    @ObservedObject var viewer: PhotoViewerPresentation
    let report: (Bool) -> Void

    var body: some View {
        Color.clear
            .onChange(of: viewer.state?.item?.isVideo == true, initial: true) { _, isVideo in report(isVideo) }
    }
}

/// Reads the album state that the toolbar itself does not observe.
private struct NewAlbumToolbarControl: View {
    var model: LibraryModel

    var body: some View {
        ToolbarButton(title: "New Album", systemImage: "plus", help: "New Album",
                      isEnabled: model.repository != nil && model.albumOperation == nil,
                      action: model.beginEmptyAlbumCreation)
            .equatable()
    }
}

/// The principal title. The map filter count changes while metadata loads, so it is read here.
private struct ShellToolbarTitleView: View {
    let viewer: PhotoViewerPresentation?
    let title: ShellToolbarTitle
    @Environment(LibraryModel.self) private var model
    @EnvironmentObject private var filter: LibraryFilterModel

    var body: some View {
        if let viewer {
            ViewerToolbarTitle(viewer: viewer)
        } else {
            switch title {
            case .none:
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
            case .text(let text):
                Text(text).font(.headline).lineLimit(1)
            case .album(let name):
                Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
            case .mapFilter(let collection):
                let count = model.snapshot(for: collection)?.sections.reduce(0) { $0 + $1.limit } ?? 0
                Text(count == 1 ? "1 Photo at This Location" : "\(count) Photos at This Location")
                    .font(.headline)
                    .lineLimit(1)
            case .filterStatus:
                Text(filter.statusText).font(.headline).lineLimit(1)
            }
        }
    }
}
