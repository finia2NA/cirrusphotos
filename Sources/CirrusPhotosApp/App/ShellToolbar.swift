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
///
/// Items that do not fit are hidden too and offered in the More menu (see `ToolbarFit`), so
/// AppKit's own overflow menu never appears.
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
    @State private var fitMetrics = ToolbarFitMetricsStore()
    /// Changes when the items that fit change, which redraws the toolbar.
    @State private var fitGeneration = 0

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
            ToolbarFitReader(collapsedIDs: showsTitleContent ? [] : [ShellToolbarItem.title.rawValue],
                             widthKeys: [ShellToolbarItem.title.rawValue: titleWidthKey],
                             revision: fitGeneration) { metrics in
                let before = fitSteps
                fitMetrics.metrics = metrics
                guard fitSteps != before else { return }
                // Items appear and leave as the window narrows, without animating.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { fitGeneration &+= 1 }
            }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .toolbar(id: "main") { content.customizationBehavior(.disabled) }
    }

    private var inViewer: Bool { viewer != nil }
    private var collection: PhotoCollectionDescriptor? { inViewer ? nil : selectedCollection }
    private var isVideo: Bool { inViewer && viewerShowsVideo }
    private var showsSpace: Bool { !inViewer && navigation.selectedDestination != .albums }
    private var showsFolderToggle: Bool {
        !inViewer && navigation.selectedDestination == .personalLibrary &&
            !(navigation.selectedSpace == .shared && model.sharedSpaceUnavailable)
    }
    private var showsDayGrouping: Bool { collection != nil }
    private var showsStacking: Bool { collection != nil && preferences.stackingCandidates != .off }
    private var muteLabel: String { preferences.videoMuted ? "Unmute Video" : "Mute Video" }

    /// The items that apply to the current state, whether or not they fit.
    private var applicableItems: Set<ShellToolbarItem> {
        var items: Set<ShellToolbarItem> = [hasTitle ? .title : .titlePlaceholder, .activity]
        if backLabel != nil { items.insert(.back) }
        if showsSpace { items.insert(.space) }
        if inViewer && !isVideo { items.formUnion([.zoom, .rotate]) }
        if showsFolderToggle || showsDayGrouping { items.insert(.viewOptions) }
        if !inViewer && (collection != nil || showsCardGrid) { items.formUnion([.size, .sizeButtons]) }
        if collection != nil { items.formUnion([.shape, .filter, .rotate]) }
        if inViewer && preferences.showsViewerToolbarTools { items.insert(.overlays) }
        if isVideo { items.insert(.mute) }
        if inViewer || collection != nil { items.formUnion([.favorite, .info]) }
        if !inViewer && collection == nil && navigation.selectedDestination == .albums { items.insert(.newAlbum) }
        return items
    }

    private var hasTitle: Bool { inViewer || title != .none }

    /// Whether the principal item shows a title rather than its placeholder.
    private var showsTitleContent: Bool { shows(.title) }

    /// The viewer and browser titles are measured apart. A width measured in one does not hold
    /// for the other, and using it would hide items for a moment after switching between them.
    private var titleWidthKey: String { inViewer ? "title.viewer" : "title.browser" }

    /// The steps taken to make the applicable items fit, in order.
    private var fitSteps: [ShellToolbarItem.FitStep] {
        let applicable = applicableItems
        let steps = (inViewer ? ShellToolbarItem.viewerFitSteps : ShellToolbarItem.browserFitSteps)
            .filter { applicable.contains($0.item) }
        let kept = applicable.subtracting(steps.flatMap { [$0.item] + ($0.replacement.map { [$0] } ?? []) })
        let metrics = fitMetrics.metrics
        var widths = ShellToolbarItem.estimatedWidths.merging(metrics.widths) { $1 }
        widths[ShellToolbarItem.title.rawValue] = widths[titleWidthKey]
        let count = ToolbarFit.stepCount(kept: kept.map(\.rawValue),
                                         steps: steps.map { ToolbarFit.Step(item: $0.item.rawValue,
                                                                            replacement: $0.replacement?.rawValue) },
                                         widths: widths, available: metrics.available)
        return Array(steps.prefix(count))
    }

    /// The items the fit steps took out of the toolbar, including the ones they replaced.
    private var removedToFit: Set<ShellToolbarItem> { Set(fitSteps.map(\.item)) }

    /// The items in the More menu, in the order they left the toolbar.
    private var moreItems: [ShellToolbarItem] {
        fitSteps.filter { $0.replacement == nil }.map { $0.item == .sizeButtons ? .size : $0.item }
    }

    private func shows(_ item: ShellToolbarItem) -> Bool {
        guard applicableItems.contains(item), !removedToFit.contains(item) else { return false }
        // A replacement shows only once it has replaced its item.
        let replaced = ShellToolbarItem.browserFitSteps.filter { $0.replacement == item }.map(\.item)
        return replaced.allSatisfy(removedToFit.contains)
    }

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
        .hidden(!shows(.back))
        ToolbarItem(id: "space", placement: .navigation) {
            Picker("Space", selection: $navigation.selectedSpace) {
                Text("Personal Space").tag(PhotoSpace.personal)
                Text("Shared Space").tag(PhotoSpace.shared)
            }
            .pickerStyle(.menu)
            .fixedSize()
        }
        .hidden(!shows(.space))
        ToolbarSpacer(.fixed, placement: .navigation)
            .hidden(!shows(.space))
        ToolbarItem(id: "zoom", placement: .navigation) {
            if let viewer { ViewerZoomControl(viewer: viewer) }
        }
        .hidden(!shows(.zoom))
    }

    /// The view options, then the thumbnail size and shape controls, as two groups. Fixed spacers
    /// do not reliably separate groups, so the view options are one item in its own pill.
    @ToolbarContentBuilder
    private var browserViewItems: some CustomizableToolbarContent {
        ToolbarItem(id: "viewOptions", placement: .navigation) {
            HStack(spacing: 2) {
                if showsFolderToggle {
                    let showsFolders = navigation.showsFolders
                    let title = showsFolders ? "Show Timeline" : "Browse Folders"
                    ToolbarButton(title: title, systemImage: showsFolders ? "folder" : "photo.on.rectangle",
                                  help: title) { [navigation] in navigation.showsFolders.toggle() }
                        .equatable()
                }
                if showsDayGrouping { BrowserDayGroupingControl(preferences: preferences) }
                if showsStacking { BrowserStackingControl(preferences: preferences) }
            }
            .toolbarPill()
        }
        .sharedBackgroundVisibility(.hidden)
        .hidden(!shows(.viewOptions))
        ToolbarSpacer(.fixed, placement: .navigation)
            .hidden(!shows(.viewOptions))
        ToolbarItem(id: "size", placement: .navigation) {
            LibrarySizeControl(value: $preferences.itemsPerRow)
        }
        .hidden(!shows(.size))
        ToolbarItem(id: "sizeButtons", placement: .navigation) {
            LibrarySizeButtons(preferences: preferences)
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(!shows(.sizeButtons))
        ToolbarItem(id: "shape", placement: .navigation) {
            BrowserThumbnailShapeControl(preferences: preferences)
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(!shows(.shape))
    }

    /// The principal item is as wide as its title, and a point wide without one or when it does not
    /// fit. The toolbar gives an item its ideal width and never shrinks it, so a reserved width
    /// would hide the other items while leaving empty space in the middle. The item is never
    /// hidden: without it, the trailing items move next to the leading ones.
    @ToolbarContentBuilder
    private var titleItem: some CustomizableToolbarContent {
        ToolbarItem(id: "title", placement: .principal) {
            ShellToolbarTitleView(viewer: viewer, title: title, isCollapsed: !shows(.title))
                .frame(maxWidth: 360)
        }
        .sharedBackgroundVisibility(.hidden)
    }

    @ToolbarContentBuilder
    private var overlayItems: some CustomizableToolbarContent {
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItem(id: "overlays", placement: .primaryAction) {
            HStack(spacing: 2) {
                ViewerOverlayButton(isOn: preferences.showsFilmstrip, name: "Filmstrip",
                                    offSymbol: "film", onSymbol: "film.fill") { [preferences] in
                    preferences.showsFilmstrip.toggle()
                }
                ViewerOverlayButton(isOn: preferences.showsHistogram, name: "Histogram",
                                    offSymbol: "chart.bar", onSymbol: "chart.bar.fill") { [preferences] in
                    preferences.showsHistogram.toggle()
                }
                ViewerOverlayButton(isOn: preferences.showsHighlightPeaking, name: "Highlight Peaking",
                                    offSymbol: "circle.lefthalf.striped.horizontal",
                                    onSymbol: "circle.lefthalf.striped.horizontal.inverse") { [preferences] in
                    preferences.showsHighlightPeaking.toggle()
                }
                ViewerOverlayButton(isOn: preferences.showsFocusEdges, name: "Focus Edges",
                                    offSymbol: "scope", onSymbol: "dot.scope") { [preferences] in
                    preferences.showsFocusEdges.toggle()
                }
            }
            .toolbarPill()
        }
        .sharedBackgroundVisibility(.hidden)
        .hidden(!shows(.overlays))
        ToolbarSpacer(.fixed, placement: .primaryAction)
            .hidden(!shows(.overlays))
    }

    @ToolbarContentBuilder
    private var primaryItems: some CustomizableToolbarContent {
        ToolbarItem(id: "filter", placement: .primaryAction) {
            LibraryFilterToolbarControl()
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(!shows(.filter))
        ToolbarItem(id: "mute", placement: .primaryAction) {
            ToolbarButton(title: muteLabel,
                          systemImage: preferences.videoMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                          help: muteLabel) { [preferences] in preferences.videoMuted.toggle() }
                .equatable()
        }
        .hidden(!shows(.mute))
        ToolbarItem(id: "rotate", placement: .primaryAction) {
            if let viewer {
                ViewerRotationControls(viewer: viewer)
                    .frame(height: ToolbarMetrics.controlHeight)
            } else {
                BrowserRotationControls(model: model)
                    .frame(height: ToolbarMetrics.controlHeight)
            }
        }
        .hidden(!shows(.rotate))
        ToolbarItem(id: "favorite", placement: .primaryAction) {
            if let viewer {
                ViewerFavoriteControl(viewer: viewer, model: model)
                    .frame(height: ToolbarMetrics.controlHeight)
            } else if let collection {
                BrowserFavoriteControl(model: model, collection: collection)
                    .frame(height: ToolbarMetrics.controlHeight)
            }
        }
        .hidden(!shows(.favorite))
        ToolbarItem(id: "newAlbum", placement: .primaryAction) {
            NewAlbumToolbarControl(model: model)
        }
        .hidden(!shows(.newAlbum))
        ToolbarItem(id: ToolbarFit.moreID, placement: .primaryAction) {
            ShellToolbarMoreMenu(items: moreItems, viewer: viewer,
                                 collection: collection, navigation: navigation,
                                 showsFolderToggle: showsFolderToggle, showsDayGrouping: showsDayGrouping,
                                 showsStacking: showsStacking, muteLabel: muteLabel)
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(moreItems.isEmpty)
        ToolbarItem(id: "info", placement: .primaryAction) {
            InfoPanelToolbarControl()
                .frame(height: ToolbarMetrics.controlHeight)
        }
        .hidden(!shows(.info))
        ToolbarSpacer(.fixed, placement: .primaryAction)
            .hidden(!shows(.info))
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
    let isCollapsed: Bool
    @Environment(LibraryModel.self) private var model
    @EnvironmentObject private var filter: LibraryFilterModel

    var body: some View {
        if isCollapsed {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        } else if let viewer {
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

/// The shell toolbar's items, by toolbar item id.
enum ShellToolbarItem: String, CaseIterable {
    case back, space, zoom, viewOptions, size, sizeButtons, shape, title, overlays, filter, mute, rotate, favorite,
         newAlbum, info, activity
    /// The principal item without its title. It has no toolbar item of its own.
    case titlePlaceholder

    /// One way to make room: move `item` to the More menu, or show `replacement` in its place.
    struct FitStep: Equatable {
        var item: ShellToolbarItem
        var replacement: ShellToolbarItem?
    }

    /// In the viewer, the inspection tools leave first, then the other controls, then Info, then
    /// the title. Back and Activity always stay.
    static let viewerFitSteps: [FitStep] = [.overlays, .favorite, .rotate, .mute, .zoom, .info]
        .map { FitStep(item: $0) } + [FitStep(item: .title, replacement: .titlePlaceholder)]

    /// In the browser, rotation and favorites leave first, then the other controls, with the
    /// thumbnail size as two buttons once its slider does not fit. Info stays longest.
    static let browserFitSteps: [FitStep] = [
        FitStep(item: .rotate), FitStep(item: .favorite), FitStep(item: .size, replacement: .sizeButtons),
        FitStep(item: .title, replacement: .titlePlaceholder), FitStep(item: .newAlbum), FitStep(item: .shape),
        FitStep(item: .filter), FitStep(item: .viewOptions), FitStep(item: .space), FitStep(item: .sizeButtons),
        FitStep(item: .info),
    ]

    /// Widths for items not yet measured, such as one that has not fit since the window opened. The
    /// title's placeholder is never measured: AppKit reserves this much for its point-wide view.
    static let estimatedWidths: [String: CGFloat] = [
        ToolbarFit.moreID: 36, "back": 36, "space": 119, "zoom": 138, "viewOptions": 132, "size": 153,
        "sizeButtons": 72, "shape": 37, "title.viewer": 160, "title.browser": 160, "overlays": 174, "filter": 36,
        "mute": 36, "rotate": 74, "favorite": 36, "newAlbum": 36, "info": 36, "activity": 45,
        "titlePlaceholder": 36,
    ]
}

/// The controls of the items that did not fit, in the toolbar's More menu.
private struct ShellToolbarMoreMenu: View {
    let items: [ShellToolbarItem]
    let viewer: PhotoViewerPresentation?
    let collection: PhotoCollectionDescriptor?
    @ObservedObject var navigation: NavigationModel
    let showsFolderToggle: Bool
    let showsDayGrouping: Bool
    let showsStacking: Bool
    let muteLabel: String
    @Environment(LibraryModel.self) private var model
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var filter: LibraryFilterModel
    @EnvironmentObject private var infoPanel: InfoPanelModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Menu {
            ForEach(items, id: \.self) { item in
                section(item)
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .toolbarIconOnly()
        .help("More")
    }

    @ViewBuilder
    private func section(_ item: ShellToolbarItem) -> some View {
        switch item {
        case .overlays:
            Section {
                Toggle("Show Filmstrip", isOn: $preferences.showsFilmstrip)
                Toggle("Show Histogram", isOn: $preferences.showsHistogram)
                Toggle("Show Highlight Peaking", isOn: $preferences.showsHighlightPeaking)
                Toggle("Show Focus Edges", isOn: $preferences.showsFocusEdges)
            }
        case .shape:
            Toggle("Crop Thumbnails to Square", isOn: $preferences.cropsThumbnailsToSquare)
        case .size:
            Section {
                Button("Larger Thumbnails") { preferences.adjustItemsPerRow(by: -1) }
                Button("Smaller Thumbnails") { preferences.adjustItemsPerRow(by: 1) }
            }
        case .viewOptions:
            Section {
                if showsFolderToggle {
                    Button(navigation.showsFolders ? "Show Timeline" : "Browse Folders") {
                        navigation.showsFolders.toggle()
                    }
                }
                if showsDayGrouping { Toggle("Group by Day", isOn: $preferences.groupsByDay) }
                if showsStacking { Toggle("Stack Photos", isOn: $preferences.stacksPhotos) }
            }
        case .filter:
            Button("Filter Photos…") { filter.presentFromMoreMenu() }
                .disabled(!filter.isReady)
        case .favorite:
            if let viewer {
                ViewerFavoriteMenuButton(viewer: viewer)
            } else if let collection {
                Button("Toggle Favorite") { model.toggleSelectionFavorite() }
                    .disabled(!(model.canToggleBrowserFavorite && model.timelineVerified(for: collection)))
            }
        case .rotate:
            Section {
                if let viewer {
                    ViewerRotateMenuButtons(viewer: viewer)
                } else {
                    Button("Rotate Selected Photos Left") { model.rotateSelection(.counterClockwise) }
                        .disabled(!model.canRotate)
                    Button("Rotate Selected Photos Right") { model.rotateSelection(.clockwise) }
                        .disabled(!model.canRotate)
                }
            }
        case .mute:
            Button(muteLabel) { preferences.videoMuted.toggle() }
        case .newAlbum:
            Button("New Album") { model.beginEmptyAlbumCreation() }
                .disabled(model.repository == nil || model.albumOperation != nil)
        case .zoom:
            if let viewer { ViewerZoomMenuButtons(viewer: viewer) }
        case .space:
            Picker("Space", selection: $navigation.selectedSpace) {
                Text("Personal Space").tag(PhotoSpace.personal)
                Text("Shared Space").tag(PhotoSpace.shared)
            }
            .pickerStyle(.inline)
        case .info:
            Button(infoPanel.isVisible ? "Hide Info" : "Show Info") {
                if infoPanel.isVisible { dismissWindow(id: InfoPanelScene.id) } else { openWindow(id: InfoPanelScene.id) }
            }
        case .back, .title, .titlePlaceholder, .activity, .sizeButtons:
            EmptyView()
        }
    }
}

/// The thumbnail size as two buttons, for when the slider does not fit.
private struct LibrarySizeButtons: View {
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        let range = AppPreferences.itemsPerRowRange
        HStack(spacing: 2) {
            ToolbarButton(title: "Smaller Thumbnails", systemImage: "minus", help: "Smaller Thumbnails",
                          isEnabled: preferences.itemsPerRow < range.upperBound) { [preferences] in
                preferences.adjustItemsPerRow(by: 1)
            }
            .equatable()
            ToolbarButton(title: "Larger Thumbnails", systemImage: "plus", help: "Larger Thumbnails",
                          isEnabled: preferences.itemsPerRow > range.lowerBound) { [preferences] in
                preferences.adjustItemsPerRow(by: -1)
            }
            .equatable()
        }
    }
}

/// Reads the viewer's favorite state, which the menu itself does not observe.
private struct ViewerFavoriteMenuButton: View {
    @ObservedObject var viewer: PhotoViewerPresentation
    @Environment(LibraryModel.self) private var model

    var body: some View {
        let mark = viewer.state?.item.map { model.favoriteMark($0, in: viewer.collection) } ?? .none
        Button(mark == .all ? "Remove from Favorites" : "Add to Favorites", action: viewer.toggleFavorite)
            .disabled(!viewer.canToggleFavorite)
    }
}

private struct ViewerRotateMenuButtons: View {
    @ObservedObject var viewer: PhotoViewerPresentation

    var body: some View {
        Button("Rotate Photo Left") { viewer.rotate(.counterClockwise) }
            .disabled(!viewer.canRotate)
        Button("Rotate Photo Right") { viewer.rotate(.clockwise) }
            .disabled(!viewer.canRotate)
    }
}

/// The zoom slider's range, in steps of a factor of two.
private struct ViewerZoomMenuButtons: View {
    @ObservedObject var viewer: PhotoViewerPresentation

    var body: some View {
        Section {
            Button("Zoom In") { viewer.zoom = min(16, viewer.zoom * 2) }
                .disabled(viewer.zoom >= 16)
            Button("Zoom Out") { viewer.zoom = max(1, viewer.zoom / 2) }
                .disabled(viewer.zoom <= 1)
            Button("Zoom to Fit") { viewer.zoom = 1 }
                .disabled(viewer.zoom == 1)
        }
    }
}

/// Fixed toolbar spacers do not reliably split shared backgrounds, so a group of buttons that
/// must stand apart is one item that draws its own glass, with the shared background hidden.
/// Each button keeps its own tooltip.
private extension View {
    func toolbarPill() -> some View {
        padding(.horizontal, 8)
            .frame(height: ToolbarMetrics.controlHeight)
            .glassEffect(.regular, in: Capsule())
    }
}
