import AppKit
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

/// Hosts visible rows, owns scroll intent and page demand, and bridges AppKit input
/// to SwiftUI callbacks. Selection input and menus live in extensions.
extension LibraryBrowserScrollView {
    @MainActor
    final class Coordinator {
        weak var scroll: NSScrollView?
        weak var document: FlippedDocumentView?
        var observers: [NSObjectProtocol] = []
        var index: LibraryIndex?
        var timelineSnapshot: TimelineSnapshot?
        var selectionAuthority: PhotoSelectionAuthority?
        var sourceAlbumID: Int64?
        var allowsPersonalActions = true
        var allowsAlbumMembership = true
        var allowsDownloads = true
        var allowsFileDrag = true
        var geometry: LibraryViewportGeometry?
        var header: BrowserHeaderConfiguration?
        var emptyContent: AnyView?
        var emptyRevision = 0
        var window: LibraryPageWindow?
        var pages: [Int: LibraryPage] = [:]
        var errors: [Int: String] = [:]
        var pageSignatures: [Int: Int] = [:]
        var rowRevisions: [Int: Int] = [:]
        var viewRevision = 0
        var hosts: [String: NSHostingView<AnyView>] = [:]
        var hostRevisions: [String: (Int, Int)] = [:]
        /// Visible photo cells by ordinal, and hidden cells ready for reuse.
        var cells: [Int: BrowserPhotoCellView] = [:]
        var cellPool: [BrowserPhotoCellView] = []
        var measuredLayoutPending = false
        var cellRevisions: [Int: CellRevision] = [:]
        static let cellPoolLimit = 160
        /// Visible heading and status labels by key, and hidden labels ready for reuse.
        var labels: [String: BrowserLabelView] = [:]
        var labelPool: [BrowserLabelView] = []
        var selectionFramesKey: (rows: UUID, indexes: IndexSet)?
        /// Running counts reported by the "Viewport layout" signpost.
        var hostsCreated = 0
        var hostsUpdated = 0
        var eventTask: Task<Void, Never>?
        var demandTask: Task<Void, Never>?
        var revision = -1
        var filterMembership: [[Int64]]?
        var stackMembers: [Int64: [Int64]] = [:]
        var stackSummaries: [Int64: PhotoStackSummary] = [:]
        var stackFiles: StackFiles { StackFiles(members: stackMembers, summaries: stackSummaries) }
        /// The selection's favorite mark as last published with the command state.
        var publishedSelectionFavorite: FavoriteMark?
        var rebasing = false
        var retryRevision = 0
        var allowNetwork = false
        var thumbnailSize: ThumbnailSize = .m
        var repository: CachedPhotosRepository?
        /// Owns file drags started from this browser.
        weak var session: AppSession?
        var collection: PhotoCollectionDescriptor = .library(.personal)
        var onVisibleDay: ((String) -> Void)?
        var dayJumps: BrowserDayJumps?
        var lastVisibleDay: String?
        var unavailableOffline = false
        var colorScheme: ColorScheme = .light
        var onRetry: (() -> Void)?
        var onOpenPhoto: ((PhotoViewerOpenRequest) -> Void)?
        var onAlbumMenu: ((NSMenu, BrowserCommandSnapshot) -> Void)?
        var onAnnotationMenu: ((NSMenu, BrowserCommandSnapshot) -> Void)?
        var onDownload: ((BrowserCommandSnapshot, PhotoDownloadKind, Bool, PhotoFileKind?) -> Void)?
        var onCopy: ((BrowserCommandSnapshot) -> Void)?
        var onDelete: ((BrowserCommandSnapshot) -> Void)?
        var onEdit: ((BrowserCommandSnapshot, PhotoItem?, URL, PhotoFileKind?) -> Void)?
        var onSelectionStateChanged: ((BrowserSelectionState) -> Void)?
        var onCommandStateChanged: ((BrowserCommandSnapshot, ((BrowserSelectionCommand) -> Void)?) -> Void)?
        var onRestorationAnchorChanged: ((PhotoTimelineRestorationAnchor) -> Void)?
        var onFilterEdgeDemand: (([Int], LibraryFilterScanDirection, UInt64) -> Void)?
        var demandedVisible: [Int] = []
        var demandedPrefetch: [Int] = []
        var suppressFeedback = false
        var scrollIntent = BrowserScrollIntentCoordinator()
        var feedbackTask: Task<Void, Never>?
        var restorationFeedbackTask: Task<Void, Never>?
        var pendingReveal: (id: UUID, completion: (CGRect?) -> Void)?
        var selectionState = BrowserSelectionState()
        var selection: LibrarySelection {
            get { selectionState.selection }
            set { selectionState.selection = newValue }
        }
        /// Whether cells crop to their square slot and aspect-fill it.
        var cropsToSquare = false
        let thumbnailFailures = ThumbnailFailureRegistry()
        var connectionTask: Task<Void, Never>?
        weak var connectionRepository: CachedPhotosRepository?
        let commandOwner = UUID()
        var pointer = BrowserPointerInteraction()
        var pointerShift = false
        var pointerOption = false
        var marqueeSelection: BrowserMarqueeSelection?
        var autoscrollTask: Task<Void, Never>?
        var pendingOpen: BrowserPendingOpen?
        var selectionEpoch: UInt64 = 0
        var selectAfterRevealItemID: Int64?
        weak var sourceProxy: NSView?
        weak var bridge: LibraryBrowserBridge?
        /// A carried selection's screen position, applied once the grid has its width.
        var pendingSelectionFocus: BrowserSelectionFocus?

        func configure(_ input: LibraryBrowserScrollView) {
            guard let scroll else { return }
            let reusesWindow = collection == input.collection && repository === input.repository && window != nil
            let carriedFocus = input.bridge.selectionFocus
            bridge = input.bridge
            collection = input.collection
            timelineSnapshot = input.snapshot
            selectionAuthority = input.authority
            sourceAlbumID = input.sourceAlbumID
            allowsPersonalActions = input.allowsPersonalActions
            allowsAlbumMembership = input.allowsAlbumMembership
            allowsDownloads = input.allowsDownloads
            allowsFileDrag = input.allowsFileDrag
            onVisibleDay = input.onVisibleDay
            onRetry = input.onRetry
            onOpenPhoto = input.onOpenPhoto
            onAlbumMenu = input.onAlbumMenu
            onAnnotationMenu = input.onAnnotationMenu
            onDownload = input.onDownload
            onCopy = input.onCopy
            onDelete = input.onDelete
            onEdit = input.onEdit
            onSelectionStateChanged = input.onSelectionStateChanged
            onCommandStateChanged = input.onCommandStateChanged
            onRestorationAnchorChanged = input.onRestorationAnchorChanged
            onFilterEdgeDemand = input.onFilterEdgeDemand
            (scroll as? TimelineScrollView)?.userScroll = { [weak self] direction, generation in
                self?.userDidScroll(direction, generation: generation)
            }
            scrollIntent.captureRestoration(input.restorationAnchor)
            input.bridge.revealHandler = { [weak self] request, completion in
                self?.reveal(request, completion: completion)
            }
            input.bridge.focusHandler = { [weak self] in
                (self?.scroll as? TimelineScrollView)?.focusTimeline()
            }
            repository = input.repository
            session = input.session
            observeConnectionRestorations()
            let insetAnchor = geometry?.anchor(at: visibleTop(in: scroll))
            let oldInsets = scroll.contentInsets
            // The grid gap also separates the first row from the toolbar, so its selection ring shows.
            let gap = CGFloat(FixedPhotoGrid.gap)
            let insets = NSEdgeInsets(top: input.contentTopInset + gap, left: gap, bottom: 0, right: gap)
            scroll.contentInsets = insets
            let insetsChanged = abs(oldInsets.top - insets.top) > 0.5 ||
                abs(oldInsets.left - insets.left) > 0.5 ||
                abs(oldInsets.right - insets.right) > 0.5 ||
                abs(oldInsets.bottom - insets.bottom) > 0.5
            if thumbnailSize != input.thumbnailSize { viewRevision += 1 }
            thumbnailSize = input.thumbnailSize
            if colorScheme != input.colorScheme { viewRevision += 1 }
            colorScheme = input.colorScheme
            let width = availableWidth(in: scroll)
            if header?.identity != input.header?.identity { viewRevision += 1 }
            header = input.header
            emptyContent = input.emptyContent
            if emptyContent != nil { emptyRevision += 1 }
            let headerHeight = header.map { Double($0.height(width)) } ?? 0
            let rebuilding = revision != input.revision
            if rebuilding {
                let oldIndex = index
                let previous = geometry?.anchor(at: visibleTop(in: scroll))
                let selectionFocus = carriedFocus.flatMap {
                    input.selectionState.carriedFrom == $0.collection && $0.collection != input.collection ? $0 : nil
                }
                cancelPointerInteraction()
                pendingOpen = nil
                let preserveFilter = reusesWindow && collection.isLibraryFilter &&
                    filterMembership != nil && input.filterMembership != nil
                if preserveFilter {
                    eventTask?.cancel()
                    demandTask?.cancel()
                    demandedVisible = []
                    demandedPrefetch = []
                    rebasing = true
                } else if reusesWindow {
                    // Pages stay on screen in their new sections while the window rebases, so a
                    // timeline change never empties the grid.
                    let carried = oldIndex.map {
                        DayPageRebaser.rebase(pages: pages, from: $0.sections, to: input.snapshot.sections, collection: input.collection,
                                              removed: input.repository.pendingRemovalIDs(in: input.collection))
                    } ?? [:]
                    detachWindowEvents()
                    rebasing = true
                    pages = carried
                    pageSignatures = carried.mapValues(Self.signature)
                } else { stopWindow() }
                let newIndex = LibraryIndex(snapshot: input.snapshot)
                index = newIndex
                geometry = LibraryViewportGeometry(index: newIndex, width: width,
                                                   itemsPerRow: input.itemsPerRow,
                                                   cropsThumbnailsToSquare: input.cropsThumbnailsToSquare,
                                                   groupsByDay: input.groupsByDay,
                                                   contentOrigin: headerHeight,
                                                   measuredAspectRatios: geometry?.measuredAspectRatios ?? [:])
                applySquarePresentation(input.cropsThumbnailsToSquare)
                if preserveFilter, let oldMembership = filterMembership, let newMembership = input.filterMembership {
                    pages = FilterPageRebaser.rebase(pages: pages, membership: newMembership, sourceAuthority: input.filterAuthority)
                    geometry?.reconcile(pages: pages)
                    selectionState.rebaseFilter(to: newIndex.fingerprint, oldMembership: oldMembership,
                                                newMembership: newMembership, stackMembers: input.stackMembers)
                    pageSignatures = Dictionary(uniqueKeysWithValues: pages.map { ($0.key, Self.signature($0.value)) })
                    errors.removeAll()
                } else {
                    geometry?.reconcile(pages: pages)
                    selectionState = input.selectionState
                    selectionState.carriedFrom = nil
                    selectionState.bind(to: newIndex.fingerprint)
                }
                filterMembership = input.filterMembership
                publishSelection()
                revision = input.revision
                allowNetwork = input.allowNetwork
                if !reusesWindow {
                    window = LibraryPageWindow(repository: input.repository, collection: input.collection, maximumPages: 8)
                }
                updateDocumentHeight()
                if let geometry, let target = scrollIntent.rebuild(index: newIndex, geometry: geometry,
                    previousIndex: oldIndex, visibleAnchor: previous, timelineVerified: input.allowNetwork) {
                    scrollTo(target)
                }
                pendingSelectionFocus = selectionFocus
                startEvents(rebasingTo: newIndex, filterMembership: preserveFilter ? input.filterMembership : nil,
                            filterAuthority: preserveFilter ? input.filterAuthority : nil)
            } else {
                if allowNetwork != input.allowNetwork {
                    allowNetwork = input.allowNetwork
                    if let index {
                        scrollIntent.timelineDidVerify(index: index, verified: input.allowNetwork)
                    }
                    viewRevision += 1
                    demandedVisible = []
                    demandedPrefetch = []
                }
                if let current = geometry {
                    let widthChanged = abs(current.width - width) > 0.5
                    let columnsChanged = current.itemsPerRow != input.itemsPerRow
                    let presentationChanged = current.cropsThumbnailsToSquare != input.cropsThumbnailsToSquare
                    let groupingChanged = current.groupsByDay != input.groupsByDay
                    if widthChanged || columnsChanged || presentationChanged || groupingChanged || abs(current.contentOrigin - headerHeight) > 0.5 {
                        let preserved = visiblePhotoAnchor(current, in: scroll)
                        geometry?.setLayout(width: width, itemsPerRow: input.itemsPerRow,
                                            cropsThumbnailsToSquare: input.cropsThumbnailsToSquare,
                                            groupsByDay: input.groupsByDay,
                                            contentOrigin: headerHeight, pages: pages)
                        selection.endExtension()
                        cancelPointerInteraction()
                        pendingOpen = nil
                        // A square preference change alone only resizes the visible frame inside
                        // the stable slots, so no row is rebuilt.
                        if widthChanged || columnsChanged || groupingChanged { viewRevision += 1 }
                        applySquarePresentation(input.cropsThumbnailsToSquare)
                        updateDocumentHeight()
                        if let preserved, let target = geometry?.y(for: preserved.anchor) { scrollTo(target - preserved.distance) }
                    }
                }
            }
            updateDocumentHeight()
            if stackMembers != input.stackMembers || stackSummaries != input.stackSummaries {
                stackMembers = input.stackMembers
                stackSummaries = input.stackSummaries
                viewRevision += 1
            }
            if unavailableOffline != input.unavailableOffline {
                unavailableOffline = input.unavailableOffline
                viewRevision += 1
            }
            if retryRevision != input.retryRevision {
                retryRevision = input.retryRevision
                errors.removeAll()
                demandedVisible = []
                demandedPrefetch = []
                viewRevision += 1
            }
            if dayJumps !== input.dayJumps {
                dayJumps = input.dayJumps
                dayJumps?.onRequest = { [weak self] in
                    guard let self, self.applyDayJump() else { return }
                    self.viewportChanged()
                }
            }
            // A pending scrubber jump wins over keeping the anchor across an inset change.
            if !applyDayJump(), insetsChanged, !rebuilding, let insetAnchor,
               let target = geometry?.y(for: insetAnchor) {
                scrollTo(target)
            }
            viewportChanged()
            publishCommandState(active: (scroll as? TimelineScrollView)?.browserCommandContextActive == true)
        }

        /// Square cells aspect-fill; the next layout gives each visible cell its new frame.
        func applySquarePresentation(_ cropsToSquare: Bool) {
            self.cropsToSquare = cropsToSquare
            for cell in cells.values { cell.fillsFrame = cropsToSquare }
        }

        func updateCellSelection() {
            for (ordinal, cell) in cells { cell.selected = selection.contains(ordinal) }
        }

        /// Hides a cell and returns it to the pool, keeping keyboard focus in the browser.
        func recycle(_ cell: BrowserPhotoCellView) {
            if cell.window?.firstResponder === cell { (scroll as? TimelineScrollView)?.focusTimeline() }
            cell.resetForReuse()
            cell.isHidden = true
            if cellPool.count < Self.cellPoolLimit { cellPool.append(cell) } else { cell.removeFromSuperview() }
        }

        /// Recycles every visible cell and label; `detach` also removes pooled ones from the document.
        func removeAllCells(detach: Bool) {
            for cell in cells.values { recycle(cell) }
            cells.removeAll()
            cellRevisions.removeAll()
            for label in labels.values { recycle(label) }
            labels.removeAll()
            if detach {
                cellPool.forEach { $0.removeFromSuperview() }
                cellPool.removeAll()
                labelPool.forEach { $0.removeFromSuperview() }
                labelPool.removeAll()
            }
        }

        func recycle(_ label: BrowserLabelView) {
            label.isHidden = true
            if labelPool.count < 60 { labelPool.append(label) } else { label.removeFromSuperview() }
        }

        /// Shows a heading or status line, reusing the label already shown for `key` or a pooled one.
        func placeLabel(_ key: String, text: String, style: BrowserLabelView.Style, slot: CGRect,
                        wanted: inout Set<String>, document: NSView) {
            wanted.insert(key)
            let label: BrowserLabelView
            if let existing = labels[key] {
                label = existing
            } else if let pooled = labelPool.popLast() {
                label = pooled
                label.isHidden = false
                labels[key] = label
            } else {
                label = BrowserLabelView(style: style)
                if let overlay = (document as? FlippedDocumentView)?.overlay {
                    document.addSubview(label, positioned: .below, relativeTo: overlay)
                } else { document.addSubview(label) }
                labels[key] = label
                hostsCreated &+= 1
            }
            if label.style != style { label.apply(style) }
            if label.stringValue != text { label.stringValue = text }
            label.place(in: slot)
        }

        /// A thumbnail revealed the shape of an item listed without a resolution: refit its frame
        /// after the current layout pass, since memory hits report from inside `placeCell`.
        func measuredAspectRatio(_ ratio: Double, forItem itemID: Int64) {
            guard geometry?.setMeasuredAspectRatio(ratio, forItem: itemID) == true else { return }
            guard !measuredLayoutPending else { return }
            measuredLayoutPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                measuredLayoutPending = false
                viewportChanged()
                updateSelectionDrawing()
            }
        }

        func openFromCell(_ ordinal: Int, anchor: PhotoViewerSourceAnchor) {
            guard let item = loadedItem(ordinal) else { return }
            let page = pages[item.sectionIndex]
            let seed = PhotoViewerSeed(sectionIndex: item.sectionIndex, pageOffset: item.pageOffset,
                item: item.photo, page: page?.completeItems, pageVerified: page?.verified ?? item.verified)
            openFromAccessibility(ordinal, request: PhotoViewerOpenRequest(seed: seed, source: anchor))
        }

        /// Shows `item` in a visible cell at `frame`, reusing the cell already showing that
        /// ordinal or a pooled one. Content is re-applied only when rows or view state changed.
        func placeCell(_ item: LibraryViewportGeometry.RowItem, frame: CGRect, geometry: LibraryViewportGeometry,
                       document: NSView, repository: CachedPhotosRepository) {
            let cell: BrowserPhotoCellView
            if let existing = cells[item.ordinal] {
                cell = existing
            } else {
                if let pooled = cellPool.popLast() {
                    cell = pooled
                    cell.frame = frame
                } else {
                    cell = BrowserPhotoCellView(frame: frame)
                    if let overlay = (document as? FlippedDocumentView)?.overlay {
                        document.addSubview(cell, positioned: .below, relativeTo: overlay)
                    } else { document.addSubview(cell) }
                    hostsCreated &+= 1
                }
                cell.isHidden = false
                cells[item.ordinal] = cell
                cellRevisions[item.ordinal] = nil
            }
            let revision = CellRevision(rows: geometry.rowsRevision, view: viewRevision,
                                        item: item.photo, verified: item.verified)
            // Rows rematerialize on every page arrival; only a changed item or view state reconfigures.
            if let previous = cellRevisions[item.ordinal],
               (previous.rows == revision.rows && previous.view == revision.view) || previous.sameContent(as: revision) {
                if previous.rows != revision.rows { cellRevisions[item.ordinal] = revision }
            } else {
                cellRevisions[item.ordinal] = revision
                hostsUpdated &+= 1
                let ordinal = item.ordinal
                cell.onSelect = { [weak self] in self?.selectFromAccessibility(ordinal) }
                cell.onCommand = { [weak self] in self?.perform($0) }
                cell.onActivate = { [weak self] anchor in self?.openFromCell(ordinal, anchor: anchor) }
                cell.onMeasuredAspectRatio = { [weak self] itemID, ratio in self?.measuredAspectRatio(ratio, forItem: itemID) }
                cell.fillsFrame = cropsToSquare
                cell.configure(BrowserPhotoCellContent(item: item.photo, ordinal: ordinal, repository: repository,
                                                       size: thumbnailSize, allowNetwork: item.verified,
                                                       collection: collection, failures: thumbnailFailures,
                                                       stackFileCount: stackMembers[item.photo.id].map { $0.count + 1 } ?? 0,
                                                       stackMemberFavorites: stackSummaries[item.photo.id]?.favoriteMembers ?? 0),
                               selected: selection.contains(ordinal))
            }
            if cell.frame != frame {
                cell.frame = frame
            }
        }

        func stop() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            feedbackTask?.cancel()
            restorationFeedbackTask?.cancel()
            emitCurrentRestorationAnchor()
            scrollIntent.stop()
            cancelSupersededReveal()
            selectAfterRevealItemID = nil
            cancelPointerInteraction()
            onCommandStateChanged?(.inactive, nil)
            stopWindow()
            hosts.values.forEach { $0.removeFromSuperview() }
            hosts.removeAll()
            hostRevisions.removeAll()
            removeAllCells(detach: true)
            connectionTask?.cancel()
            connectionTask = nil
            connectionRepository = nil
        }

        /// When the NAS answers again, failures from before stop counting and visible cells
        /// that failed load again; cells scrolled to later load normally.
        func observeConnectionRestorations() {
            guard connectionRepository !== repository || connectionTask == nil else { return }
            connectionTask?.cancel()
            connectionTask = nil
            connectionRepository = repository
            guard let repository else { return }
            connectionTask = Task { [weak self] in
                for await epoch in await repository.connectionRestorations() {
                    guard let self, !Task.isCancelled else { return }
                    self.thumbnailFailures.epoch = epoch
                    self.cells.values.forEach { $0.retryAfterConnectionRestored() }
                }
            }
        }

        func stopWindow() {
            if let window { Task { await window.cancelAll() } }
            window = nil
            detachWindowEvents()
        }

        func detachWindowEvents() {
            eventTask?.cancel()
            demandTask?.cancel()
            eventTask = nil
            demandTask = nil
            rebasing = false
            pages.removeAll()
            errors.removeAll()
            pageSignatures.removeAll()
            rowRevisions.removeAll()
            demandedVisible = []
            demandedPrefetch = []
            hosts.values.forEach { $0.removeFromSuperview() }
            hosts.removeAll()
            hostRevisions.removeAll()
            removeAllCells(detach: false)
        }

        func startEvents(rebasingTo index: LibraryIndex? = nil, filterMembership: [[Int64]]? = nil, filterAuthority: [[Bool]]? = nil) {
            guard let window else { return }
            eventTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                if let index { await window.rebase(to: index, filterMembership: filterMembership, filterAuthority: filterAuthority) }
                guard !Task.isCancelled else { return }
                do {
                    guard let self, self.window === window else { return }
                    self.rebasing = false
                    self.viewportChanged()
                    // A rebase carries the window's pages to their new sections; show them now
                    // rather than leaving the grid empty until the window's next page event.
                    if index != nil { await self.applyRetainedPages(of: window) }
                }
                for await event in await window.events() {
                    guard let self, !Task.isCancelled else { break }
                    switch event {
                    case .failure(let section, let message):
                        self.errors[section] = message
                        self.rowRevisions[section, default: 0] += 1
                    case .page, .removed: break
                    }
                    // Events use a bounded newest buffer, so reconcile against the authoritative window.
                    guard await self.applyRetainedPages(of: window) else { break }
                }
            }
        }

        @discardableResult
        private func applyRetainedPages(of window: LibraryPageWindow) async -> Bool {
            let retained = await window.retainedPages()
            guard !Task.isCancelled, self.window === window else { return false }
            apply(retained)
            return true
        }

        private func apply(_ retained: [LibraryPage]) {
            let signposter = SynologyDiagnostics.browserSignposts
            let applyInterval = signposter.beginInterval("Apply pages", id: signposter.makeSignpostID(),
                                                         "\(retained.count) pages")
            defer { signposter.endInterval("Apply pages", applyInterval) }
            let anchor = scroll.flatMap { scroll in geometry?.anchor(at: visibleTop(in: scroll)) }
            pages = Dictionary(uniqueKeysWithValues: retained.map { ($0.sectionIndex, $0) })
            let newSignatures = Dictionary(uniqueKeysWithValues: retained.map { ($0.sectionIndex, Self.signature($0)) })
            let newMembership = Dictionary(uniqueKeysWithValues: retained.map { ($0.sectionIndex, Self.membershipSignature($0)) })
            if selectionState.reconcileMembership(newMembership) {
                pendingOpen = nil
                cancelPointerInteraction()
                publishSelection()
            }
            persistSelectionState()
            for (section, signature) in newSignatures where pageSignatures[section] != signature {
                rowRevisions[section, default: 0] += 1
            }
            pageSignatures = newSignatures
            // A favorite change reaches the toolbar heart with the page that shows it.
            if displayedSelectionFavorite() != publishedSelectionFavorite, let scroll = scroll as? TimelineScrollView {
                publishCommandState(active: scroll.browserCommandContextActive)
            }
            errors = errors.filter { demandedVisible.contains($0.key) }
            geometry?.reconcile(pages: pages)
            refreshMarqueeSelection()
            updateDocumentHeight()
            if let index, let geometry {
                switch scrollIntent.reconcile(pages: pages, index: index, geometry: geometry, timelineVerified: allowNetwork) {
                case .scroll(let target): scrollTo(target)
                case .reveal(let id, let itemID): finishRevealIfPossible(id: id, itemID: itemID)
                case .settled:
                    if selectAfterRevealItemID != nil {
                        selection.replace(with: nil)
                        selectAfterRevealItemID = nil
                        publishSelection()
                    }
                    cancelSupersededReveal()
                case .preserveViewport:
                    if let anchor, let target = geometry.y(for: anchor) { scrollTo(target) }
                }
            }
            viewportChanged()
            openPendingIfPossible()
        }

        func viewportChanged() {
            guard let scroll, let document else { return }
            _ = applyPendingSelectionFocus()
            defer { updateSelectionFocus() }
            let signposter = SynologyDiagnostics.browserSignposts
            let layoutInterval = signposter.beginInterval("Viewport layout", id: signposter.makeSignpostID())
            let createdBefore = hostsCreated, updatedBefore = hostsUpdated
            defer {
                signposter.endInterval("Viewport layout", layoutInterval,
                                       "created \(self.hostsCreated - createdBefore) updated \(self.hostsUpdated - updatedBefore)")
            }
            if let current = geometry {
                let width = availableWidth(in: scroll)
                if abs(current.width - width) > 0.5 {
                    let preserved = visiblePhotoAnchor(current, in: scroll)
                    geometry?.setLayout(width: width, itemsPerRow: current.itemsPerRow,
                                        cropsThumbnailsToSquare: current.cropsThumbnailsToSquare,
                                        groupsByDay: current.groupsByDay,
                                        contentOrigin: header.map { Double($0.height(width)) } ?? 0, pages: pages)
                    selection.endExtension()
                    cancelPointerInteraction()
                    pendingOpen = nil
                    viewRevision += 1
                    updateDocumentHeight()
                    if let preserved, let target = geometry?.y(for: preserved.anchor) { scrollTo(target - preserved.distance) }
                }
            }
            guard let geometry, let index, let repository else { return }
            let visible = scroll.contentView.bounds
            let y = visibleTop(in: scroll)
            let height = visibleHeight(in: scroll)
            let clipY = Double(visible.minY)
            scrollIntent.viewportMoved(to: clipY)
            cancelSupersededReveal()
            let overscan = min(240, height * 0.35)
            let range = geometry.sliceRange(y: max(0, y - overscan), height: height + 2 * overscan)
            var wanted: Set<String> = []
            var wantedCells: Set<Int> = []
            var wantedLabels: Set<String> = []
            if let header {
                addHost("album-header", frame: CGRect(x: 0, y: 0, width: geometry.width, height: geometry.contentOrigin),
                        content: header.content(repository, geometry.width),
                        revision: (viewRevision, 0), wanted: &wanted, document: document)
            }
            if let emptyContent, geometry.slices.isEmpty {
                addHost("empty", frame: CGRect(x: 0, y: geometry.contentOrigin, width: geometry.width,
                    height: max(240, visibleHeight(in: scroll) - geometry.contentOrigin)),
                    content: emptyContent, revision: (viewRevision, emptyRevision), wanted: &wanted, document: document)
            }
            let visibleSections = geometry.sectionIndices(y: max(0, y - overscan),
                                                          height: height + 2 * overscan)
            for position in range {
                let slice = geometry.slices[position]
                let section = slice.source.sectionIndex
                if slice.heading {
                    placeLabel("h:\(slice.source.dayID)", text: slice.source.dayID, style: .heading,
                               slot: CGRect(x: 0, y: slice.y, width: geometry.width, height: 32),
                               wanted: &wantedLabels, document: document)
                }
                let statusSlot = geometry.statusFrame(forSlice: position)
                let statusKey = "\(slice.source.dayID):\(slice.source.dayRange.lowerBound)"
                if let page = pages[section] {
                    // A page kept unverified across a timeline change may be short until it is reread.
                    if page.verified && page.slots.count <= slice.source.pageRange.lowerBound {
                        placeLabel("e:" + statusKey, text: "No photos in this section", style: .status,
                                   slot: statusSlot, wanted: &wantedLabels, document: document)
                    }
                } else if errors[section] == nil {
                    placeLabel("p:" + statusKey, text: unavailableOffline ? "Unavailable offline" : "Loading photos…",
                               style: .status, slot: statusSlot, wanted: &wantedLabels, document: document)
                } else {
                    // Rare: a failed section keeps its SwiftUI message and Retry button.
                    let message = errors[section] ?? ""
                    addHost("p:\(slice.source.dayID):\(slice.source.dayRange.lowerBound)",
                            frame: statusSlot,
                            content: AnyView(HStack {
                                HostedPlaceholder(message: message)
                                if errors[section] != nil { Button("Retry", action: onRetry ?? {}) }
                            }),
                            revision: (viewRevision, rowRevisions[section] ?? 0),
                            wanted: &wanted, document: document)
                }
                for row in geometry.rows(in: position) {
                    let rowY = slice.y + row.y
                    guard rowY + row.layout.height >= y - overscan,
                          rowY <= y + height + overscan else { continue }
                    for item in row.items {
                        guard let frame = geometry.frame(forItem: item.photo.id) else { continue }
                        wantedCells.insert(item.ordinal)
                        placeCell(item, frame: frame, geometry: geometry, document: document, repository: repository)
                    }
                }
            }
            for ordinal in cells.keys where !wantedCells.contains(ordinal) {
                if let cell = cells.removeValue(forKey: ordinal) { recycle(cell) }
                cellRevisions.removeValue(forKey: ordinal)
            }
            for key in hosts.keys where !wanted.contains(key) {
                hosts.removeValue(forKey: key)?.removeFromSuperview()
                hostRevisions.removeValue(forKey: key)
            }
            for key in labels.keys where !wantedLabels.contains(key) {
                if let label = labels.removeValue(forKey: key) { recycle(label) }
            }
            if !suppressFeedback, !geometry.slices.isEmpty {
                let day = geometry.slices[geometry.slice(at: y)].source.dayID
                if day != lastVisibleDay {
                    lastVisibleDay = day
                    feedbackTask?.cancel()
                    feedbackTask = Task { [weak self] in
                        await Task.yield()
                        guard let self, !Task.isCancelled, self.lastVisibleDay == day else { return }
                        self.onVisibleDay?(day)
                    }
                }
            }
            // Demand all viewport sections; immediate neighbors are optional prefetch.
            let first = visibleSections.first ?? 0, last = visibleSections.last ?? first
            var prefetch: [Int] = []
            if first > 0 { prefetch.append(first - 1) }
            if last + 1 < index.sections.count { prefetch.append(last + 1) }
            var demandedSections = visibleSections
            if demandedSections.count < 8,
               let restorationSection = scrollIntent.nextSectionToVerify(index: index, allowNetwork: allowNetwork),
               !demandedSections.contains(restorationSection) {
                demandedSections.append(restorationSection)
            }
            if !rebasing && (demandedSections != demandedVisible || prefetch != demandedPrefetch) {
                demandedVisible = demandedSections
                demandedPrefetch = prefetch
                demandTask?.cancel()
                if let window {
                    let network = allowNetwork
                    let retry = retryRevision
                    let preceding = demandTask
                    demandTask = Task {
                        _ = await preceding?.value
                        guard !Task.isCancelled else { return }
                        await window.update(index: index, allowNetwork: network,
                                            visible: demandedSections, prefetch: prefetch,
                                            retryRevision: retry)
                    }
                }
            }
            if scrollIntent.canPersistViewport {
                scheduleRestorationFeedback()
            }
            updateSelectionDrawing()
        }

        func userDidScroll(_ direction: LibraryFilterScanDirection, generation: UInt64) {
            guard collection.isLibraryFilter, let scroll, let geometry else { return }
            let top = visibleTop(in: scroll)
            let height = visibleHeight(in: scroll)
            guard LibraryFilterEdgeDemandGeometry.resolve(direction: direction, top: top,
                    viewportHeight: height, documentHeight: geometry.totalHeight) != nil else { return }
            let sections = geometry.sectionIndices(y: top, height: height)
            guard !sections.isEmpty else { return }
            onFilterEdgeDemand?(sections, direction, generation)
        }

        func reveal(_ request: BrowserRevealRequest, completion: @escaping (CGRect?) -> Void) {
            guard let index, let geometry else { completion(nil); return }
            pendingOpen = nil
            cancelPointerInteraction()
            let target = scrollIntent.reveal(request, index: index, geometry: geometry)
            cancelSupersededReveal()
            guard let target else { completion(nil); return }
            pendingReveal = (request.id, completion)
            selectAfterRevealItemID = request.selectOnCompletion ? request.itemID : nil
            scrollTo(target)
            viewportChanged()
            finishRevealIfPossible(id: request.id, itemID: request.itemID)
        }

        func finishRevealIfPossible(id: UUID, itemID: Int64) {
            guard scrollIntent.revealID == id, let scroll, let geometry,
                  let frame = geometry.frame(forItem: itemID) else { return }
            scrollIntent.revealPositioned(id: id)
            if selectAfterRevealItemID == itemID,
               let ordinal = index?.ordinalForLoadedItemID(itemID, pages: pages) {
                selection.replace(with: ordinal)
                selectAfterRevealItemID = nil
                publishSelection()
            }
            scrollTo(frame.midY - visibleHeight(in: scroll) / 2)
            viewportChanged()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scrollIntent.revealID == id else { return }
                guard let scroll = self.scroll, let document = self.document,
                      let content = scroll.window?.contentView,
                      let current = self.geometry?.frame(forItem: itemID) else {
                    self.finishReveal(id: id, rect: nil)
                    return
                }
                let rect = document.convert(current, to: content)
                self.finishReveal(id: id, rect: content.bounds.intersects(rect) ? rect : nil)
            }
        }

        func finishReveal(id: UUID, rect: CGRect?) {
            guard scrollIntent.finishReveal(id: id), pendingReveal?.id == id else { return }
            let completion = pendingReveal?.completion
            pendingReveal = nil
            completion?(rect)
            scheduleRestorationFeedback()
        }

        func cancelSupersededReveal() {
            guard let pendingReveal, pendingReveal.id != scrollIntent.revealID else { return }
            self.pendingReveal = nil
            selectAfterRevealItemID = nil
            pendingReveal.completion(nil)
        }
        func scheduleRestorationFeedback() {
            restorationFeedbackTask?.cancel()
            restorationFeedbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled else { return }
                self.emitCurrentRestorationAnchor()
            }
        }

        func emitCurrentRestorationAnchor() {
            if let restoration = scrollIntent.restoration {
                onRestorationAnchorChanged?(restoration)
                return
            }
            guard let scroll, let index, let anchor = geometry?.anchor(at: visibleTop(in: scroll)),
                  index.sections.indices.contains(anchor.sectionIndex) else { return }
            onRestorationAnchorChanged?(PhotoTimelineRestorationAnchor(
                itemID: anchor.itemID,
                dayID: anchor.dayID,
                sectionOffsetHint: index.sections[anchor.sectionIndex].offset,
                localOffset: anchor.localOffset,
                sectionFraction: anchor.fraction
            ))
        }

        /// Content is built only when a host is created or its revision changed.
        func addHost(_ key: String, frame: CGRect, content: @autoclosure () -> AnyView,
                             revision: (Int, Int), wanted: inout Set<String>, document: NSView) {
            wanted.insert(key)
            let signposter = SynologyDiagnostics.browserSignposts
            if let host = hosts[key] {
                if host.frame != frame { host.frame = frame }
                if let previous = hostRevisions[key], previous != revision {
                    let interval = signposter.beginInterval("Update host", id: signposter.makeSignpostID())
                    host.rootView = AnyView(content().environment(\.colorScheme, colorScheme))
                    signposter.endInterval("Update host", interval)
                    hostRevisions[key] = revision
                    hostsUpdated &+= 1
                }
            } else {
                let interval = signposter.beginInterval("Create host", id: signposter.makeSignpostID())
                let root = AnyView(content().environment(\.colorScheme, colorScheme))
                let host = NSHostingView(rootView: root)
                host.frame = frame
                if let overlay = (document as? FlippedDocumentView)?.overlay {
                    document.addSubview(host, positioned: .below, relativeTo: overlay)
                } else { document.addSubview(host) }
                signposter.endInterval("Create host", interval)
                hosts[key] = host
                hostRevisions[key] = revision
                hostsCreated &+= 1
            }
        }

        func visiblePhotoAnchor(_ geometry: LibraryViewportGeometry, in scroll: NSScrollView)
            -> (anchor: LibraryViewportGeometry.Anchor, distance: Double)? {
            let top = visibleTop(in: scroll)
            let position = max(top, geometry.contentOrigin + geometry.headingHeight)
            guard position < top + visibleHeight(in: scroll), let anchor = geometry.anchor(at: position) else { return nil }
            return (anchor, position - top)
        }

        func updateDocumentHeight() {
            guard let scroll, let document, let geometry else { return }
            let frame = CGRect(x: 0, y: 0, width: CGFloat(availableWidth(in: scroll)),
                               height: max(CGFloat(geometry.totalHeight) + (emptyContent == nil ? 0 : 240), scroll.contentSize.height))
            if document.frame != frame { document.frame = frame }
            document.overlay?.frame = document.bounds
        }

        /// Scrolls to the latest scrubber request once per request, when the timeline is laid out.
        func applyDayJump() -> Bool {
            guard let request = dayJumps?.latest, let index, let geometry,
                  let target = scrollIntent.jump(id: request.id, dayID: request.dayID,
                                                 index: index, geometry: geometry) else { return false }
            cancelSupersededReveal()
            pendingOpen = nil
            cancelPointerInteraction()
            scrollTo(target)
            return true
        }

        func scrollTo(_ y: Double) {
            guard let scroll, let geometry else { return }
            suppressFeedback = true
            let maximum = max(0, geometry.totalHeight - visibleHeight(in: scroll))
            let target = min(max(0, y), maximum)
            let clipTarget = target - Double(scroll.contentInsets.top)
            scrollIntent.didScrollProgrammatically(to: clipTarget)
            scroll.contentView.scroll(to: CGPoint(x: -scroll.contentInsets.left, y: clipTarget))
            scroll.reflectScrolledClipView(scroll.contentView)
            suppressFeedback = false
        }

        static func signature(_ page: LibraryPage) -> Int {
            var hash = Hasher()
            hash.combine(page.verified)
            hash.combine(page.slots.count)
            for slot in page.slots {
                hash.combine(slot.itemID)
                hash.combine(slot.verified)
                guard let item = slot.item else { continue }
                hash.combine(item.isFavorite)
                hash.combine(item.displayAspectRatio)
                let thumbnail = item.additional?.thumbnail
                hash.combine(thumbnail?.unitID)
                hash.combine(thumbnail?.cacheKey)
                hash.combine(thumbnail?.sm)
                hash.combine(thumbnail?.m)
                hash.combine(thumbnail?.xl)
            }
            return hash.finalize()
        }

        static func membershipSignature(_ page: LibraryPage) -> Int {
            var hash = Hasher()
            hash.combine(page.slots.count)
            for slot in page.slots { hash.combine(slot.itemID) }
            return hash.finalize()
        }

        func availableWidth(in scroll: NSScrollView) -> Double {
            max(1, Double(scroll.contentSize.width - scroll.contentInsets.left - scroll.contentInsets.right))
        }

        /// Records the first selected photo on screen for a browser that may replace this one.
        func updateSelectionFocus() {
            guard let scroll, let geometry, let bridge else { return }
            let top = visibleTop(in: scroll), bottom = top + visibleHeight(in: scroll)
            let indexes = selection.indexes
            var focus: BrowserSelectionFocus?
            if let first = geometry.firstOrdinal(inVerticalRange: top...bottom),
               let ordinal = indexes.integerGreaterThanOrEqualTo(first),
               let frame = geometry.slotFrame(for: ordinal), Double(frame.minY) < bottom {
                focus = BrowserSelectionFocus(collection: collection, rank: indexes.count(in: 0..<ordinal),
                                              offset: Double(frame.minY) - top)
            }
            bridge.selectionFocus = focus
        }

        /// After a carried selection, scrolls so the same selected photo stays at its place on
        /// screen, once the grid is laid out. Returns whether it scrolled.
        func applyPendingSelectionFocus() -> Bool {
            guard let focus = pendingSelectionFocus, let scroll, let geometry,
                  geometry.width > 1, visibleHeight(in: scroll) > 1 else { return false }
            pendingSelectionFocus = nil
            let indexes = selection.indexes
            guard !indexes.isEmpty else { return false }
            let ordinal = indexes[indexes.index(indexes.startIndex, offsetBy: min(focus.rank, indexes.count - 1))]
            guard let frame = geometry.slotFrame(for: ordinal) else { return false }
            scrollIntent.holdViewport()
            scrollTo(Double(frame.minY) - focus.offset)
            return true
        }

        func visibleTop(in scroll: NSScrollView) -> Double {
            max(0, Double(scroll.contentView.bounds.minY + scroll.contentInsets.top))
        }

        func visibleHeight(in scroll: NSScrollView) -> Double {
            max(1, Double(scroll.contentView.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom))
        }
    }
}

/// What a visible cell was last configured from. The rows token short-circuits the
/// common case; after a page arrival the item itself decides whether anything changed.
struct CellRevision {
    let rows: UUID
    let view: Int
    let item: PhotoItem
    let verified: Bool

    func sameContent(as other: CellRevision) -> Bool {
        view == other.view && verified == other.verified && item == other.item
    }
}
