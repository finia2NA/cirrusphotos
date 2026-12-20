import AppKit
import SwiftUI
import SynologyAPI
import PhotoCache

enum ToolbarMetrics {
    static let controlHeight: CGFloat = 36
}

extension View {
    /// Keeps a toolbar button's label to its icon. A Label in a toolbar item otherwise measures
    /// with its title, and `ToolbarFit` would reserve that wider width.
    func toolbarIconOnly() -> some View { labelStyle(.iconOnly) }
}

struct LibrarySizeControl: View {
    @Binding var value: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "minus").accessibilityHidden(true)
            Slider(value: Binding(get: { Double(13 - value) },
                                  set: { value = 13 - Int($0.rounded()) }), in: 3...10, step: 1)
                .controlSize(.small)
                .frame(width: 110)
                .accessibilityLabel("Thumbnail size")
                .accessibilityValue("\(value) items per row")
            Image(systemName: "plus").accessibilityHidden(true)
        }
        .frame(height: ToolbarMetrics.controlHeight)
        .padding(.horizontal, 4)
        .imageScale(.small)
        .help("Thumbnail size")
    }
}

struct ViewerZoomControl: View {
    @ObservedObject var viewer: PhotoViewerPresentation
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "minus.magnifyingglass").accessibilityHidden(true)
            Slider(value: $viewer.zoom, in: 1...16)
                .frame(width: 96)
                .accessibilityLabel("Zoom")
                .accessibilityValue("\(Int((viewer.zoom * 100).rounded())) percent of fit")
            Image(systemName: "plus.magnifyingglass").accessibilityHidden(true)
        }
        .frame(height: ToolbarMetrics.controlHeight)
        .padding(.horizontal, 4)
        .imageScale(.small)
    }
}

/// A toolbar button that redraws only when what it shows changes. Its owner may re-render on
/// every model update; an unchanged button then keeps its tooltip open. `action` is not compared,
/// so it must not depend on the state it was created in.
struct ToolbarButton: View, @MainActor Equatable {
    let title: String
    let systemImage: String
    let help: String
    var accessibilityLabel: String?
    var accessibilityValue: String?
    var isEnabled = true
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.systemImage == rhs.systemImage && lhs.help == rhs.help
            && lhs.accessibilityLabel == rhs.accessibilityLabel && lhs.accessibilityValue == rhs.accessibilityValue
            && lhs.isEnabled == rhs.isEnabled
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .toolbarIconOnly()
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(accessibilityValue ?? "")
        .help(help)
    }
}

/// The toolbar favorite button: an outlined, striped or filled heart, redrawn only when it changes.
struct FavoriteToolbarButton: View, @MainActor Equatable {
    let title: String
    let mark: FavoriteMark
    let help: String
    var accessibilityLabel: String?
    var isEnabled = true
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.mark == rhs.mark && lhs.help == rhs.help
            && lhs.accessibilityLabel == rhs.accessibilityLabel && lhs.isEnabled == rhs.isEnabled
    }

    var body: some View {
        Button(action: action) {
            Label { Text(title) } icon: { FavoriteMarkSymbol(mark: mark) }
        }
        .toolbarIconOnly()
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(mark == .some ? "Some favorites" : "")
        .help(help)
    }
}

/// Two buttons that rotate left and right under one tooltip, redrawn only when they change.
struct ToolbarRotationButtons: View, @MainActor Equatable {
    let leftTitle: String
    let rightTitle: String
    let help: String
    let isEnabled: Bool
    let rotate: (PhotoRotationDirection) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.leftTitle == rhs.leftTitle && lhs.rightTitle == rhs.rightTitle && lhs.help == rhs.help
            && lhs.isEnabled == rhs.isEnabled
    }

    var body: some View {
        HStack(spacing: 2) {
            Button { rotate(.counterClockwise) } label: {
                Label(leftTitle, systemImage: "rotate.left")
            }
            Button { rotate(.clockwise) } label: {
                Label(rightTitle, systemImage: "rotate.right")
            }
        }
        .toolbarIconOnly()
        .disabled(!isEnabled)
        .help(help)
    }
}

/// The shell owns the viewer as optional navigation state, so it only observes changes to
/// that reference. This child observes the presentation itself and refreshes as soon as the
/// selected item's metadata arrives or its favorite state changes.
struct ViewerFavoriteControl: View {
    @ObservedObject var viewer: PhotoViewerPresentation
    var model: LibraryModel

    var body: some View {
        // In a stacked view the mark counts the stack's hidden files too.
        let mark = viewer.state?.item.map { model.favoriteMark($0, in: viewer.collection) } ?? .none
        FavoriteToolbarButton(title: mark == .all ? "Remove from Favorites" : "Add to Favorites", mark: mark,
                              help: viewer.state?.favoriteFailure ?? "Toggle Favorite (.)",
                              isEnabled: viewer.canToggleFavorite,
                              action: viewer.toggleFavorite)
            .equatable()
    }
}

/// Toggles the shared browser between aspect-fitted and square-cropped thumbnails.
/// The Library menu's "Crop Thumbnails to Square" command is the discoverable equivalent.
struct BrowserThumbnailShapeControl: View {
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        Button {
            preferences.cropsThumbnailsToSquare.toggle()
        } label: {
            Label(preferences.cropsThumbnailsToSquare ? "Use Aspect-Fit Thumbnails" : "Crop Thumbnails to Square",
                  systemImage: preferences.cropsThumbnailsToSquare
                      ? "rectangle.arrowtriangle.2.inward"
                      : "rectangle.arrowtriangle.2.outward")
        }
        .toolbarIconOnly()
        .accessibilityLabel(preferences.cropsThumbnailsToSquare ? "Use Aspect-Fit Thumbnails" : "Crop Thumbnails to Square")
        .help(preferences.cropsThumbnailsToSquare
              ? "Crop Thumbnails to Square (on)"
              : "Crop Thumbnails to Square (off)")
    }
}

/// Switches the shared browser between day-headed rows and one continuous grid.
/// The View menu's "Group by Day" command is the equivalent.
struct BrowserDayGroupingControl: View {
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        let title = preferences.groupsByDay ? "Don't Group by Day" : "Group by Day"
        ToolbarButton(title: title, systemImage: preferences.groupsByDay ? "calendar" : "square.grid.3x3",
                      help: title) { preferences.groupsByDay.toggle() }
            .equatable()
    }
}

/// Turns stacking of same-name photos on or off while a stacking rule is set in Settings.
/// The View menu's "Stack Photos" command is the equivalent.
struct BrowserStackingControl: View {
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        let title = preferences.stacksPhotos ? "Don't Stack Photos" : "Stack Photos"
        ToolbarButton(title: title,
                      systemImage: preferences.stacksPhotos ? "square.stack.3d.up.fill" : "square.stack.3d.up.slash",
                      help: title) { preferences.stacksPhotos.toggle() }
            .equatable()
    }
}

struct BrowserFavoriteControl: View {
    var model: LibraryModel
    let collection: PhotoCollectionDescriptor

    var body: some View {
        let enabled = canToggle
        FavoriteToolbarButton(title: "Toggle Favorite", mark: enabled ? model.browserSelectionFavorite : .none,
                              help: "Toggle Favorite (.)", accessibilityLabel: accessibilityLabel,
                              isEnabled: enabled, action: model.toggleSelectionFavorite)
            .equatable()
    }

    private var canToggle: Bool {
        model.canToggleBrowserFavorite && model.timelineVerified(for: collection)
    }

    private var accessibilityLabel: String {
        let count = model.browserSelectionFileCount
        if count == 0 {
            return "Toggle Favorite"
        } else if count == 1 {
            return "Toggle Favorite for 1 Selected Item"
        } else {
            return "Toggle Favorite for \(count) Selected Items"
        }
    }
}

struct ViewerRotationControls: View {
    @ObservedObject var viewer: PhotoViewerPresentation
    var body: some View {
        ToolbarRotationButtons(leftTitle: "Rotate Photo Left", rightTitle: "Rotate Photo Right",
                               help: "Rotate photo", isEnabled: viewer.canRotate, rotate: viewer.rotate)
            .equatable()
    }
}

struct BrowserRotationControls: View {
    var model: LibraryModel
    var body: some View {
        ToolbarRotationButtons(leftTitle: "Rotate Selected Photos Left", rightTitle: "Rotate Selected Photos Right",
                               help: "Rotate selected photos", isEnabled: model.canRotate,
                               rotate: model.rotateSelection)
            .equatable()
    }
}

struct ThumbnailRotationProgressView: View {
    var model: LibraryModel
    private var progress: ThumbnailRotationProgress? { model.thumbnailRotationProgress }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.isFixingThumbnailRotations
                 ? "Fixing Thumbnail Rotations"
                 : "Rotating Thumbnail Previews")
                .font(.headline)
            if let progress {
                ProgressView(value: progress.itemProgress, total: 1)
                    .animation(.linear(duration: 0.18), value: progress.itemProgress)
                Text(status(progress)).foregroundStyle(.secondary)
                activityLog(progress.activity)
            }
            HStack {
                Spacer()
                Button(progress?.stage == .finished ? "Done" : "Cancel") {
                    model.dismissThumbnailRotation()
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(progress?.stage != .finished)
    }

    private func activityLog(_ entries: [String]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                        Text(entry)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(10)
                .textSelection(.enabled)
            }
            .frame(height: 190)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator.opacity(0.5)))
            .onAppear { scrollToLatest(entries, proxy: proxy) }
            .onChange(of: entries.count) { _, _ in scrollToLatest(entries, proxy: proxy) }
        }
        .accessibilityLabel("Thumbnail rotation activity log")
    }

    private func scrollToLatest(_ entries: [String], proxy: ScrollViewProxy) {
        guard !entries.isEmpty else { return }
        withAnimation { proxy.scrollTo(entries.count - 1, anchor: .bottom) }
    }

    private func status(_ progress: ThumbnailRotationProgress) -> String {
        if progress.stage == .finished {
            return progress.failures.isEmpty
                ? "Finished \(progress.completedItems) of \(progress.totalItems)."
                : "Finished with \(progress.failures.count) failure(s)."
        }
        let item = progress.itemID.map { " photo \($0)" } ?? ""
        if let detail = progress.detail, let itemID = progress.itemID {
            return "\(detail) for photo \(itemID) · \(progress.completedItems) of \(progress.totalItems) complete"
        }
        return "\(progress.stage.rawValue.capitalized)\(item) · \(progress.completedItems) of \(progress.totalItems) complete"
    }
}

struct InfoPanelToolbarControl: View {
    @EnvironmentObject private var infoPanel: InfoPanelModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ToolbarButton(title: infoPanel.isVisible ? "Hide Info" : "Show Info",
                      systemImage: infoPanel.isVisible ? "info.circle.fill" : "info.circle",
                      help: infoPanel.isVisible ? "Hide Info (Cmd+I)" : "Show Info (Cmd+I)",
                      action: toggle)
            .equatable()
    }

    private func toggle() {
        if infoPanel.isVisible {
            dismissWindow(id: InfoPanelScene.id)
        } else {
            openWindow(id: InfoPanelScene.id)
        }
    }
}

struct ViewerToolbarTitle: View {
    @ObservedObject var viewer: PhotoViewerPresentation
    @ObservedObject private var status: ViewerStatusModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(viewer: PhotoViewerPresentation) {
        self.viewer = viewer
        status = viewer.statusModel
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(viewer.filename)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Text([viewer.dateText, status.status.short].filter { !$0.isEmpty }.joined(separator: " · "))
                .lineLimit(1)
                .truncationMode(.tail)
                .monospacedDigit()
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        // An overlay, so the bar takes the text's width instead of widening the title.
        .padding(.bottom, 5)
        .overlay(alignment: .bottom) {
            ViewerProgressBar(model: status, reduceMotion: reduceMotion)
                .padding(.horizontal, 12)
        }
        .help(status.status.help)
        .accessibilityElement(children: .combine)
        .accessibilityHint(status.status.help)
    }
}

struct LibraryCommands: Commands {
    @Bindable var model: LibraryModel
    @ObservedObject var albumPresentation: AlbumPresentationStore
    @Bindable var activity: ActivityCenter
    @ObservedObject var preferences: AppPreferences
    @ObservedObject var infoPanel: InfoPanelModel
    @ObservedObject var filter: LibraryFilterModel
    @ObservedObject var timelineSectionLoad: TimelineSectionLoadModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            let target = model.uploadTarget
            Button(target.map { "Upload to \($0.title)…" } ?? "Upload…") { model.chooseFilesToUpload() }
                .disabled(target == nil)
        }
        // Edit: the pasteboard actions reach text fields and the browser through the
        // responder chain; Select All and Delete act on photos while the browser is active.
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                .keyboardShortcut("x", modifiers: .command)
            Button("Copy") { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
                .keyboardShortcut("c", modifiers: .command)
            Button("Paste") { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: .command)
            Button("Delete…") { model.beginItemDeletion() }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(!model.canDeleteSelection)
            Button("Select All") {
                if model.browserCommandsActive { model.performBrowserCommand(.selectAll) }
                else { NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil) }
            }
            .keyboardShortcut("a", modifiers: [.command])
            Menu("Move Selection") {
                Button("Left") { model.performBrowserCommand(.move(.left, extending: false)) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("Right") { model.performBrowserCommand(.move(.right, extending: false)) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button("Up") { model.performBrowserCommand(.move(.up, extending: false)) }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button("Down") { model.performBrowserCommand(.move(.down, extending: false)) }
                    .keyboardShortcut(.downArrow, modifiers: [])
                Divider()
                Button("Extend Left") { model.performBrowserCommand(.move(.left, extending: true)) }
                    .keyboardShortcut(.leftArrow, modifiers: [.shift])
                Button("Extend Right") { model.performBrowserCommand(.move(.right, extending: true)) }
                    .keyboardShortcut(.rightArrow, modifiers: [.shift])
                Button("Extend Up") { model.performBrowserCommand(.move(.up, extending: true)) }
                    .keyboardShortcut(.upArrow, modifiers: [.shift])
                Button("Extend Down") { model.performBrowserCommand(.move(.down, extending: true)) }
                    .keyboardShortcut(.downArrow, modifiers: [.shift])
            }
            .disabled(!model.browserCommandsActive)
        }
        SidebarCommands()
        CommandGroup(after: .toolbar) {
            Button(infoPanel.isVisible ? "Hide Info" : "Show Info") {
                if infoPanel.isVisible {
                    dismissWindow(id: InfoPanelScene.id)
                } else {
                    openWindow(id: InfoPanelScene.id)
                }
            }
            .keyboardShortcut("i", modifiers: [.command])
            Button(activity.isPresented ? "Hide Activity" : "Show Activity") { activity.togglePresented() }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            Button("Back") { model.navigateBack() }
                .keyboardShortcut(.cancelAction)
                .disabled(!model.canNavigateBack)
            Divider()
            Button("Larger Thumbnails") { preferences.adjustItemsPerRow(by: -1) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(preferences.itemsPerRow <= 3)
            Button("Smaller Thumbnails") { preferences.adjustItemsPerRow(by: 1) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(preferences.itemsPerRow >= 10)
            Toggle("Crop Thumbnails to Square", isOn: $preferences.cropsThumbnailsToSquare)
            Toggle("Group by Day", isOn: $preferences.groupsByDay)
            if preferences.stackingCandidates != .off {
                Toggle("Stack Photos", isOn: $preferences.stacksPhotos)
            }
            Toggle("Always Show Timeline", isOn: $preferences.alwaysShowsTimeline)
            Divider()
            Toggle("Show Filmstrip", isOn: $preferences.showsFilmstrip)
                .disabled(!model.canCloseViewer)
            Toggle("Show Histogram", isOn: $preferences.showsHistogram)
                .disabled(!model.canCloseViewer)
            Toggle("Show Highlight Peaking", isOn: $preferences.showsHighlightPeaking)
                .disabled(!model.canCloseViewer)
            Toggle("Show Focus Edges", isOn: $preferences.showsFocusEdges)
                .disabled(!model.canCloseViewer)
        }
        CommandMenu("Photo") {
            Button(model.canCloseViewer ? "Close Viewer" : "Open") {
                if model.canCloseViewer { model.closeViewer() }
                else { model.performBrowserCommand(.openSelected) }
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!model.canCloseViewer && !model.canOpenSelectedPhoto)
            Divider()
            Button("Favorite or Unfavorite") { model.toggleSelectionFavorite() }
                .keyboardShortcut(".", modifiers: [])
                .disabled(!model.canToggleFavorite)
            Menu("Rating") {
                ForEach(0...PhotoAnnotations.maximumRating, id: \.self) { rating in
                    Button(LibraryModel.ratingTitle(rating)) { model.setSelectionRating(rating) }
                        .keyboardShortcut(KeyEquivalent(Character(String(rating))), modifiers: [])
                }
            }
            .disabled(!model.canAnnotate)
            Button("Add Tag…") { model.promptAddTag() }
                .disabled(!model.canAnnotate)
            Button("Remove Tag…") { model.promptRemoveTag() }
                .disabled(!model.canRemoveTag)
            Divider()
            Button("Add to Album…") { model.beginAlbumOperation(.add) }
                .disabled(!model.canManageAlbumSelection)
            Menu("Add to Sidebar Album") {
                let pins = Array(albumPresentation.pinnedCollections.prefix(9))
                if pins.isEmpty {
                    Button("No Sidebar Albums") {}.disabled(true)
                }
                ForEach(Array(pins.enumerated()), id: \.element) { index, collection in
                    Button(model.albums.first { $0.collection == collection }?.name ?? "Unavailable Album") {
                        model.addSelection(toPinned: collection)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .disabled(!model.canAddSelection(toPinned: collection))
                }
            }
            Button("Remove from Album…") { model.beginAlbumOperation(.remove) }
                .disabled(!model.canRemoveAlbumSelection)
            Divider()
            Button("Rotate Left") { model.rotateSelection(.counterClockwise) }
                .disabled(!model.canRotate)
            Button("Rotate Right") { model.rotateSelection(.clockwise) }
                .disabled(!model.canRotate)
        }
        CommandMenu("Library") {
            Button("Refresh from NAS") { Task { await model.refresh() } }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.isRefreshing || model.isLoading)
            Divider()
            Button("New Album…") { model.beginAlbumOperation(.create) }
                .disabled(!model.canManageAlbumSelection)
            Divider()
            Button("Download Thumbnails…") { openWindow(id: "thumbnail-download") }
                .disabled(model.snapshot(for: .library(.personal))?.timeline.days.isEmpty != false || model.repository == nil ||
                          !model.timelineVerified(for: .library(.personal)))
            Button("Load All Timeline Sections…") {
                if timelineSectionLoad.prepare() {
                    openWindow(id: "timeline-section-load")
                }
            }
            .disabled(!timelineSectionLoad.canPresent)
            Divider()
            Menu("Thumbnail Maintenance") {
                Button("Rotate Thumbnail Previews Left") { model.rotateThumbnailPreviews(.counterClockwise) }
                Button("Rotate Thumbnail Previews Right") { model.rotateThumbnailPreviews(.clockwise) }
                Divider()
                Button("Fix Thumbnail Rotations") { model.fixThumbnailRotations() }
            }
            .disabled(!model.canRotateThumbnails || model.thumbnailRotationProgress != nil)
        }
    }
}

/// One viewer inspection overlay toggle (filmstrip, histogram, highlight peaking, focus edges).
/// State is shown by the symbol, never by colour.
struct ViewerOverlayButton: View {
    let isOn: Bool
    let name: String
    let offSymbol: String
    let onSymbol: String
    let action: () -> Void

    var body: some View {
        let title = (isOn ? "Hide " : "Show ") + name
        ToolbarButton(title: title, systemImage: isOn ? onSymbol : offSymbol, help: title, action: action)
            .equatable()
    }
}
