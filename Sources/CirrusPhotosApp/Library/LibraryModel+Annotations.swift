import AppKit
import PhotoCache
import SwiftUI
import SynologyAPI

/// Star ratings and tags for the viewer photo or the browser selection.
extension LibraryModel {
    /// What a menu needs to offer and run rating and tag edits on one target.
    struct AnnotationTarget {
        let collection: PhotoCollectionDescriptor
        /// The rating every target item shares, when already known.
        let currentRating: Int?
        /// Whether the target carries any tag, when known without resolving it.
        var hasTags: Bool? = nil
        /// Fixes the photos the edit applies to and returns how to verify them, which may happen
        /// later: an edit waits for the ones before it while the selection or viewer moves on.
        let capture: @MainActor () -> AnnotationResolver

        @MainActor func resolve() async -> SelectionAnnotationAction? { await capture()() }
    }

    typealias AnnotationResolver = @MainActor () async -> SelectionAnnotationAction?

    private enum AnnotationRequest {
        case edit(PhotoAnnotationEdit)
        /// A rating key or menu item: sets the rating, or clears it when every item already has it.
        case toggleRating(Int)
        case newTag(String)

        /// The absolute edit this request sends for the resolved items.
        func resolved(for action: SelectionAnnotationAction) -> AnnotationRequest {
            guard case .toggleRating(let rating) = self else { return self }
            return .edit(.rating(action.toggledRating(rating)))
        }

        var activityKind: ActivityKind {
            switch self {
            case .edit(.rating(let rating)), .toggleRating(let rating): .rating(rating)
            case .edit(.addTags(let tags)): .addTags(tags.map(\.name))
            case .edit(.removeTags(let tags)): .removeTags(tags.map(\.name))
            case .newTag(let name): .newTag(name)
            }
        }

        var actionName: String {
            switch self {
            case .edit(.rating), .toggleRating: "Rating"
            case .edit(.removeTags): "Remove Tag"
            case .edit(.addTags), .newTag: "Add Tag"
            }
        }
    }

    var canAnnotate: Bool {
        if let activeViewer {
            return capabilities(for: activeViewer.collection).allowsSpaceItemActions && activeViewer.canAnnotate
        }
        return browserCommandsActive && capabilities(for: browserCommandCollection).allowsSpaceItemActions &&
            browserHasSelection && timelineVerified(for: browserCommandCollection)
    }

    /// The browser snapshot the Info panel may act on: it must still describe the panel's selection.
    func infoPanelSnapshot(collection: PhotoCollectionDescriptor, selection: IndexSet) -> BrowserCommandSnapshot? {
        guard let snapshot = lastActiveBrowserSnapshot, snapshot.collection == collection,
              snapshot.selectedOrdinals == selection else { return nil }
        return snapshot
    }

    func canRateFromInfoPanel(viewerActive: Bool, collection: PhotoCollectionDescriptor, selection: IndexSet) -> Bool {
        if viewerActive {
            guard let viewer = activeViewer else { return false }
            return capabilities(for: viewer.collection).allowsSpaceItemActions && viewer.canAnnotate
        }
        return capabilities(for: collection).allowsSpaceItemActions && timelineVerified(for: collection) &&
            infoPanelSnapshot(collection: collection, selection: selection) != nil
    }

    /// Sets the rating of the Info panel's single item. The panel is its own key window,
    /// so this does not depend on the browser menu-bar command state.
    func setInfoPanelRating(_ rating: Int, viewerActive: Bool, collection: PhotoCollectionDescriptor, selection: IndexSet) {
        guard canRateFromInfoPanel(viewerActive: viewerActive, collection: collection, selection: selection) else { return }
        if viewerActive {
            performOnShownPhoto("Rating", if: { self.canAnnotate }) { [weak self] in
                guard let self, let viewer = activeViewer else { return }
                run(.edit(.rating(rating)), on: viewerAnnotationTarget(viewer))
            }
        } else if let snapshot = infoPanelSnapshot(collection: collection, selection: selection),
                  let target = browserAnnotationTarget(snapshot) {
            run(.edit(.rating(rating)), on: target)
        }
    }

    /// False only when the viewer photo is known to have no tags to remove.
    var canRemoveTag: Bool {
        guard canAnnotate else { return false }
        if let viewer = activeViewer, let item = viewer.state?.item { return !item.tags.isEmpty }
        return true
    }

    // MARK: Targets

    /// The viewer photo, or the browser selection when no viewer is open.
    private var menuBarAnnotationTarget: AnnotationTarget? {
        if let viewer = activeViewer { return viewerAnnotationTarget(viewer) }
        return browserAnnotationTarget(browserCommandSnapshot)
    }

    func browserAnnotationTarget(_ snapshot: BrowserCommandSnapshot) -> AnnotationTarget? {
        guard let repository else { return nil }
        return AnnotationTarget(collection: snapshot.collection, currentRating: nil) { [weak self] in
            let selection = snapshot.active ? snapshot.captureSelection(timeline: self?.snapshots[snapshot.collection]) : nil
            return {
                guard let selection else { return nil }
                return await SelectionAnnotationResolver(repository: repository).resolve(selection)
            }
        }
    }

    func viewerAnnotationTarget(_ viewer: PhotoViewerPresentation) -> AnnotationTarget {
        let resolver = viewer.annotationResolver()
        return AnnotationTarget(collection: viewer.collection, currentRating: viewer.state?.item?.rating,
                                hasTags: viewer.state?.item.map { !$0.tags.isEmpty }) { resolver }
    }

    // MARK: Menu bar commands

    /// Sets `rating` on the viewer photo or browser selection, or clears it when all of them already have it.
    func setSelectionRating(_ rating: Int) {
        // A held key repeats, which would set and clear the rating in turn.
        if let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat { return }
        performOnShownPhoto("Rating", if: { self.canAnnotate }) { [weak self] in
            guard let self, let target = menuBarAnnotationTarget else { return }
            run(.toggleRating(rating), on: target)
        }
    }

    func promptAddTag() {
        performOnShownPhoto("Add Tag", if: { self.canAnnotate }) { [weak self] in self?.promptAddTagNow() }
    }

    private func promptAddTagNow() {
        guard let target = menuBarAnnotationTarget else { return }
        Task { [weak self] in
            guard let self else { return }
            let suggestions = await availableTags(for: target.collection).map(\.name)
            guard let name = promptForTagName(suggestions: suggestions) else { return }
            run(.newTag(name), on: target)
        }
    }

    func promptRemoveTag() {
        performOnShownPhoto("Remove Tag", if: { self.canAnnotate }) { [weak self] in self?.promptRemoveTagNow() }
    }

    private func promptRemoveTagNow() {
        guard let target = menuBarAnnotationTarget else { return }
        Task { [weak self] in
            guard let self, let action = await target.resolve() else { return }
            let present = action.presentTags
            guard !present.isEmpty else {
                reportNotStarted("Remove Tag", error: .invalidInput("The selected photos have no tags."))
                return
            }
            guard let tag = promptForTagToRemove(present) else { return }
            run(.edit(.removeTags([tag])), on: AnnotationTarget(collection: target.collection, currentRating: nil) { { action } })
        }
    }

    // MARK: Context menus

    /// A context menu's favorite item: whether its photos are all favorites (nil while unknown),
    /// how to find out, and the toggle it performs.
    struct FavoriteMenuAction {
        let favorited: Bool?
        var resolve: (@MainActor () async -> Bool?)?
        let toggle: @MainActor () -> Void
    }

    /// Adds Add to Favorites or Remove from Favorites (when `favorite` is given), then Rating, Add Tag and Remove Tag submenus.
    func addAnnotationMenus(to menu: NSMenu, target: AnnotationTarget, favorite: FavoriteMenuAction? = nil) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        if let favorite {
            func title(_ favorited: Bool) -> String { favorited ? "Remove from Favorites" : "Add to Favorites" }
            let item = PhotoDownloadMenuItem(title: title(favorite.favorited ?? false)) { favorite.toggle() }
            menu.addItem(item)
            if let resolve = favorite.resolve {
                // Until the selection's state is known the item cannot say what it will do.
                if favorite.favorited == nil { item.isEnabled = false }
                Task {
                    guard let favorited = await resolve() else { item.isEnabled = false; return }
                    item.title = title(favorited)
                    item.isEnabled = true
                }
            }
        }

        let rating = NSMenuItem(title: "Rating", action: nil, keyEquivalent: "")
        let ratingMenu = NSMenu(title: "Rating")
        for value in 0...PhotoAnnotations.maximumRating {
            let item = PhotoDownloadMenuItem(title: Self.ratingTitle(value)) { [weak self] in
                self?.run(.toggleRating(value), on: target)
            }
            if target.currentRating == value { item.state = .on }
            ratingMenu.addItem(item)
            if value == 0 { ratingMenu.addItem(.separator()) }
        }
        rating.submenu = ratingMenu
        menu.addItem(rating)

        let add = NSMenuItem(title: "Add Tag", action: nil, keyEquivalent: "")
        let addMenu = NSMenu(title: "Add Tag")
        @MainActor func addNewTagItem() {
            addMenu.addItem(PhotoDownloadMenuItem(title: "New Tag…") { [weak self] in
                guard let self else { return }
                Task {
                    let suggestions = await self.availableTags(for: target.collection).map(\.name)
                    if let name = self.promptForTagName(suggestions: suggestions) { self.run(.newTag(name), on: target) }
                }
            })
        }
        addNewTagItem()
        add.submenu = addMenu
        menu.addItem(add)
        Task { [weak self] in
            guard let self else { return }
            let tags = await availableTags(for: target.collection)
            guard !tags.isEmpty else { return }
            addMenu.addItem(.separator())
            for tag in tags {
                addMenu.addItem(PhotoDownloadMenuItem(title: tag.name) { [weak self] in
                    self?.run(.edit(.addTags([tag])), on: target)
                })
            }
        }

        let remove = NSMenuItem(title: "Remove Tag", action: nil, keyEquivalent: "")
        let removeMenu = NSMenu(title: "Remove Tag")
        let loading = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
        loading.isEnabled = false
        removeMenu.addItem(loading)
        remove.submenu = removeMenu
        menu.addItem(remove)
        if target.hasTags == false {
            remove.submenu = nil
            remove.isEnabled = false
            return
        }
        Task { [weak self] in
            let action = await target.resolve()
            removeMenu.removeAllItems()
            let present = action?.presentTags ?? []
            guard let action, !present.isEmpty else {
                // Nothing to remove: disable the item itself rather than listing a placeholder.
                remove.submenu = nil
                remove.isEnabled = false
                return
            }
            let resolved = AnnotationTarget(collection: target.collection, currentRating: nil) { { action } }
            for tag in present {
                removeMenu.addItem(PhotoDownloadMenuItem(title: tag.name) { [weak self] in
                    self?.run(.edit(.removeTags([tag])), on: resolved)
                })
            }
        }
    }

    static func ratingTitle(_ rating: Int) -> String {
        rating == 0 ? "No Rating" : String(repeating: "★", count: rating)
    }

    // MARK: Running

    /// Captures the target now and queues its edit, so no key press is lost while an earlier edit is
    /// sent. Each edit is resolved and sent after the previous one, and a toggled rating sees its result.
    private func run(_ request: AnnotationRequest, on target: AnnotationTarget) {
        guard let repository else { return }
        let resolve = target.capture()
        let previous = annotationWriteTail, waits = pendingAnnotationEdits > 0
        pendingAnnotationEdits += 1
        annotationWriteTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { pendingAnnotationEdits -= 1 }
            guard !Task.isCancelled else { return }
            guard var action = await resolve() else {
                reportUnverified(request.actionName)
                return
            }
            if waits { action = await repository.withCurrentAnnotations(action) }
            await runAnnotation(request.resolved(for: action), action: action, repository: repository)
        }
    }

    /// Sends a resolved edit as a tracked activity. Ratings and tag changes are absolute, so their
    /// failed photos can be retried; creating a tag is not retried.
    private func runAnnotation(_ request: AnnotationRequest, action: SelectionAnnotationAction,
                               repository: CachedPhotosRepository) async {
        let items = action.items.map { ActivityItem(photo: $0, collection: action.collection) }
        var retry: ActivityRetry?
        if case .edit = request {
            retry = { [weak self] retried in
                let ids = Set(retried.compactMap(\.photoID))
                guard let self, !ids.isEmpty else { return false }
                Task { await self.runAnnotation(request, action: action.restricted(to: ids), repository: repository) }
                return true
            }
        }
        let handle = activity.begin(request.activityKind, items: items, totalCount: max(action.itemIDs.count, 1), retry: retry)
        do {
            switch request {
            case .edit(let edit): try await repository.annotate(action, edit: edit)
            case .toggleRating(let rating): try await repository.annotate(action, edit: .rating(action.toggledRating(rating)))
            case .newTag(let name): try await repository.addNewTag(named: name, to: action)
            }
            handle.succeed()
        } catch {
            handle.fail(error, operation: "Ratings and tags")
        }
    }

    /// The space's tags, from the cached-first Tags index. Empty when the collection's
    /// items can belong to more than one space.
    func availableTags(for collection: PhotoCollectionDescriptor) async -> [PhotoTag] {
        guard let repository, let space = capabilities(for: collection).source.contentScope.space else { return [] }
        for await event in await repository.collectionIndex(.tag, space: space) {
            guard case .value(let entries, _) = event else { return [] }
            return entries.map { PhotoTag(id: $0.id, name: $0.name) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return []
    }

    // MARK: Prompts

    private func promptForTagName(suggestions: [String]) -> String? {
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.addItems(withObjectValues: suggestions)
        field.completes = true
        field.numberOfVisibleItems = 10
        guard runModalAlert(
            "Add Tag",
            informativeText: "Choose an existing tag or enter a new name.",
            buttons: ["Add", "Cancel"],
            focusedAccessoryView: field
        ) else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func promptForTagToRemove(_ tags: [PhotoTag]) -> PhotoTag? {
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        popup.addItems(withTitles: tags.map(\.name))
        guard runModalAlert(
            "Remove Tag",
            informativeText: "Remove this tag from the selected photos.",
            buttons: ["Remove", "Cancel"],
            accessoryView: popup
        ), tags.indices.contains(popup.indexOfSelectedItem) else { return nil }
        return tags[popup.indexOfSelectedItem]
    }
}
