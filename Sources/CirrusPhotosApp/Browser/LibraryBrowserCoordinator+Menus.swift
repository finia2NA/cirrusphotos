import AppKit
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

/// File drags, context menus and the published command state.
extension LibraryBrowserScrollView.Coordinator {
    func isFileDragOrigin(at point: CGPoint) -> Bool {
        guard let ordinal = geometry?.ordinal(at: point) else { return false }
        return loadedItem(ordinal) != nil
    }

    func cancelFileDragGesture() { cancelPointerInteraction() }

    func beginFileDrag(at point: CGPoint, event: NSEvent) -> Bool {
        guard allowsFileDrag else { return false }
        guard let ordinal = geometry?.ordinal(at: point), let clicked = loadedItem(ordinal),
              let document, let repository, let session,
              let timelineSnapshot, let index else { return false }
        if !selection.contains(ordinal) { selection.replace(with: ordinal); publishSelection() }
        let selected = selection.indexes
        let count = selected.count
        guard count > 0, allowsAlbumMembership || clicked.photo.hasDisplayableStillImage || count > 1 else { return false }
        var known: [Int: Int64] = [:]
        var previews: [NSImage] = []
        if let image = findViewerSourceAnchor(for: clicked.photo.id, in: document)?.image { previews.append(image) }
        for (section, page) in pages {
            for (offset, slot) in page.slots.enumerated() {
                guard let selectedOrdinal = index.ordinal(sectionIndex: section, pageOffset: offset),
                      selected.contains(selectedOrdinal), let item = slot.item else { continue }
                known[selectedOrdinal] = item.id
                if previews.count < 20, selectedOrdinal != ordinal,
                   let image = findViewerSourceAnchor(for: item.id, in: document)?.image { previews.append(image) }
            }
        }
        known[ordinal] = clicked.photo.id
        let command = BrowserCommandSnapshot(owner: commandOwner, active: true, canOpen: count == 1,
            canToggleFavorite: false, collection: collection, indexFingerprint: index.fingerprint,
            selectionGeneration: selectionState.generation, selectedOrdinals: selected,
            knownItemIDsByOrdinal: known, timeline: timelineSnapshot, authority: selectionAuthority, sourceAlbumID: sourceAlbumID)
        guard let captured = command.captureSelection(timeline: timelineSnapshot) else { return false }
        // Loaded photos with distinct names are promised one file each, also when several arrive
        // in one ZIP; otherwise the selection is promised as one folder of unzipped originals.
        let loaded = selected.compactMap { loadedItem($0)?.photo }
        let stills = loaded.filter(\.hasDisplayableStillImage)
        let delivery: PhotoDragPayload.Delivery
        if loaded.count == count, let files = PhotoDragPayload.files(for: stills, stacks: stackFiles) {
            delivery = .files(files)
        } else if count == 1, stackMembers[clicked.photo.id] == nil {
            let name = clicked.photo.filename.flatMap { $0.isEmpty ? nil : $0 } ?? "Photo-\(clicked.photo.id)"
            delivery = .files([PromisedFile(itemID: clicked.photo.id, filename: URL(fileURLWithPath: name).lastPathComponent)])
        } else {
            delivery = .folder(name: "Photos")
        }
        let fileCount = stackFiles.count(selected: selected, membership: filterMembership)
        let payload = PhotoDragPayload(repository: repository, source: .selection(captured), count: fileCount, delivery: delivery)
        cancelPointerInteraction()
        return PhotoFileDragSource.begin(session: session, payload: payload, previews: previews,
                                         cropsToSquare: geometry?.cropsThumbnailsToSquare ?? false,
                                         from: document, event: event,
                                         localSelection: allowsAlbumMembership ? .init(selection: captured, sourceAlbumID: sourceAlbumID, namespace: repository.namespace, fileCount: fileCount) : nil,
                                         promisesFile: count == 1 ? clicked.photo.hasDisplayableStillImage : (loaded.count < count || !stills.isEmpty),
                                         text: dragText(for: selected))
    }

    /// Text for the drag pasteboard, available only when every selected photo is already loaded;
    /// a file promise provider cannot serve it later, and resolving would delay the drag.
    func dragText(for selected: IndexSet) -> String? {
        let items = selected.compactMap { loadedItem($0)?.photo }
        return items.count == selected.count ? SelectionText.csv(for: items, stacks: stackFiles) : nil
    }

    var canCopySelection: Bool { !selection.indexes.isEmpty && timelineSnapshot != nil && index != nil }

    /// Edit > Copy: the selection's filenames and IDs as text, resolved by the model.
    func copySelection() {
        guard canCopySelection else { return }
        var known: [Int: Int64] = [:]
        for ordinal in selection.indexes {
            if let item = loadedItem(ordinal) { known[ordinal] = item.photo.id }
        }
        onCopy?(BrowserCommandSnapshot(owner: commandOwner, active: true, canOpen: false,
            canToggleFavorite: false, collection: collection, indexFingerprint: index?.fingerprint,
            selectionGeneration: selectionState.generation, selectedOrdinals: selection.indexes,
            knownItemIDsByOrdinal: known, timeline: timelineSnapshot, authority: selectionAuthority, sourceAlbumID: sourceAlbumID))
    }

    func contextMenu(at point: CGPoint) -> NSMenu? {
        guard let ordinal = geometry?.ordinal(at: point),
              let item = loadedItem(ordinal) else { return nil }
        if !selection.contains(ordinal) { selection.replace(with: ordinal); publishSelection() }
        var known: [Int: Int64] = [:]
        for selected in selection.indexes {
            if let item = loadedItem(selected) { known[selected] = item.photo.id }
        }
        let snapshot = BrowserCommandSnapshot(owner: commandOwner, active: true, canOpen: false,
            canToggleFavorite: allowNetwork, collection: collection, indexFingerprint: index?.fingerprint,
            selectionGeneration: selectionState.generation, selectedOrdinals: selection.indexes,
            knownItemIDsByOrdinal: known, timeline: timelineSnapshot, authority: selectionAuthority, sourceAlbumID: sourceAlbumID)
        // The download submenus list the file kinds of the loaded selected photos and their stacks.
        let selected = selection.indexes.compactMap { loadedItem($0)?.photo }
        let fileKinds = PhotoFileKind.offered(
            stacks: selected.compactMap { stackSummaries[$0.id]?.fileExtensions },
            singles: selected.filter { stackSummaries[$0.id] == nil }.map { URL(fileURLWithPath: $0.filename ?? "").pathExtension }
        ).map(\.kind)
        let menu = item.photo.hasDisplayableStillImage && allowsDownloads
            ? photoDownloadMenu(fileKinds: fileKinds) { [weak self] kind, choose, files in self?.onDownload?(snapshot, kind, choose, files) }
            : NSMenu()
        if allowsPersonalActions && item.photo.hasDisplayableStillImage {
            let editSnapshot = BrowserCommandSnapshot(owner: commandOwner, active: true, canOpen: true,
                canToggleFavorite: false, collection: collection, indexFingerprint: index?.fingerprint,
                selectionGeneration: selectionState.generation, selectedOrdinals: IndexSet(integer: ordinal),
                knownItemIDsByOrdinal: [ordinal: item.photo.id], timeline: timelineSnapshot, authority: selectionAuthority, sourceAlbumID: sourceAlbumID)
            // A verified photo outside a stack is edited as itself, so a timeline that changed or a
            // metadata reset does not refuse it. A stack's hidden files need the selection's proof.
            let photo = item.verified && stackMembers[item.photo.id] == nil ? item.photo : nil
            addEditMenu(to: menu, filename: item.photo.filename,
                        stackFileExtensions: stackSummaries[item.photo.id]?.fileExtensions ?? []) { [weak self] application, files in
                self?.onEdit?(editSnapshot, photo, application, files)
            }
        }
        if allowsAlbumMembership { onAlbumMenu?(menu, snapshot) }
        if allowsFileDrag, allowNetwork { onAnnotationMenu?(menu, snapshot) }
        if allowsFileDrag, let onDelete {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(PhotoDownloadMenuItem(title: "Delete…") { onDelete(snapshot) })
        }
        return menu.items.isEmpty ? nil : menu
    }

    func publishCommandState(active: Bool) {
        let active = active && (scroll as? TimelineScrollView)?.browserCommandContextActive == true
        if !active { cancelPointerInteraction(); selection.endExtension(); pendingOpen = nil }
        let canOpen = active && selection.count == 1
        let canToggleFavorite = active && !selection.indexes.isEmpty && allowNetwork
        let callback = onCommandStateChanged, owner = commandOwner
        let handler: ((BrowserSelectionCommand) -> Void)? = active ? { [weak self] in self?.perform($0) } : nil
        // Also published while unfocused: the sidebar album shortcuts act on the shown selection.
        var knownItemIDs: [Int: Int64] = [:]
        for ordinal in selection.indexes {
            if let item = loadedItem(ordinal) { knownItemIDs[ordinal] = item.photo.id }
        }
        let favorite = displayedSelectionFavorite()
        publishedSelectionFavorite = favorite
        let snapshot = BrowserCommandSnapshot(
            owner: owner, active: active, canOpen: canOpen,
            canToggleFavorite: canToggleFavorite,
            collection: collection,
            indexFingerprint: index?.fingerprint,
            selectionGeneration: selectionState.generation,
            selectedOrdinals: selection.indexes,
            knownItemIDsByOrdinal: knownItemIDs, timeline: timelineSnapshot, authority: selectionAuthority, sourceAlbumID: sourceAlbumID,
            displayedFavorite: favorite
        )
        DispatchQueue.main.async { callback?(snapshot, handler) }
    }

    /// The selection's favorite mark as its loaded photos and stack counts show it, like the badges.
    /// Nil when a selected photo is not loaded or the selection is too large to show a state.
    func displayedSelectionFavorite() -> FavoriteMark? {
        let selected = selection.indexes
        guard (1...LibraryModel.favoriteStateSelectionLimit).contains(selected.count) else { return nil }
        var favorites = 0, files = 0
        for ordinal in selected {
            guard let photo = loadedItem(ordinal)?.photo else { return nil }
            files += 1 + (stackMembers[photo.id]?.count ?? 0)
            favorites += (photo.isFavorite ? 1 : 0) + (stackSummaries[photo.id]?.favoriteMembers ?? 0)
        }
        return FavoriteMark(favorites: favorites, files: files)
    }
}
