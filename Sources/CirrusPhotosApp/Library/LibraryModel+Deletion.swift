import PhotoCache
import SwiftUI
import SynologyAPI

/// Permanent deletion of the browser selection.
extension LibraryModel {
    var canDeleteSelection: Bool {
        _ = browserSelectionRevision  // The snapshot itself is not observed.
        return browserCommandsActive && capabilities(for: browserCommandCollection).allowsSpaceItemActions &&
        browserHasSelection && browserCommandSnapshot.timeline != nil &&
        browserCommandSnapshot.authority != nil && itemDeletion == nil && albumOperation == nil && !canCloseViewer
    }

    func beginItemDeletion() {
        guard canDeleteSelection else { return }
        beginItemDeletion(captured: browserCommandSnapshot)
    }

    /// Resolves the captured selection against verified metadata, then waits for
    /// the user's confirmation. Nothing is sent to the NAS before `confirmItemDeletion`.
    func beginItemDeletion(captured: BrowserCommandSnapshot) {
        guard itemDeletion == nil, albumOperation == nil, capabilities(for: captured.collection).allowsSpaceItemActions,
              let repository, let selection = captured.captureSelection(timeline: captured.timeline),
              selection.authority != nil, !selection.selectedOrdinals.isEmpty else { return }
        let operation = ItemDeletion(count: selection.selectedOrdinals.count, fileCount: selection.selectedOrdinals.count,
                                     collection: selection.collection)
        itemDeletion = operation
        itemDeletionTask = Task { [weak self] in
            let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection)
            guard !Task.isCancelled, let self, self.itemDeletion?.id == operation.id else { return }
            guard let resolved, !resolved.items.isEmpty else {
                self.itemDeletion = nil
                self.reportUnverified("Delete", message: "The selected items could not be verified. Try again.")
                return
            }
            self.itemDeletion?.selection = resolved
            self.itemDeletion?.count = resolved.items.count
            self.itemDeletion?.fileCount = resolved.itemsIncludingStackMembers.count
            self.itemDeletion?.loading = false
        }
    }

    func cancelItemDeletion() {
        itemDeletionTask?.cancel()
        itemDeletionTask = nil
        itemDeletion = nil
    }

    /// Closes the sheet and deletes in the background as a tracked activity. Deletion is never
    /// retried automatically.
    func confirmItemDeletion() {
        guard let operation = itemDeletion, !operation.loading,
              let selection = operation.selection, let repository else { return }
        itemDeletion = nil
        itemDeletionTask = nil
        let collection = operation.collection
        let items = selection.itemsIncludingStackMembers.map { ActivityItem(photo: $0, collection: collection) }
        let handle = activity.begin(.deleteItems, items: items)
        Task {
            let outcome: ItemDeletionOutcome
            do { outcome = try await repository.deleteItems(selection) } catch {
                // Nothing was sent, so nothing needs reloading.
                handle.fail(error, operation: "Deletion")
                return
            }
            switch outcome.result {
            case .success: handle.succeed()
            case .failure(let error):
                let failed = Self.undeletedItems(items, outcome: outcome)
                handle.fail(error, operation: "Deletion", failedItems: failed,
                            note: failed.isEmpty ? "The items are no longer on the NAS." : nil)
            }
            await reloadAfterItemDeletion(outcome.impact)
        }
    }

    /// The items a deletion left on the NAS or could not check, each with its state.
    private static func undeletedItems(_ items: [ActivityItem], outcome: ItemDeletionOutcome) -> [ActivityItem] {
        items.compactMap { item in
            guard let id = item.photoID else { return nil }
            var item = item
            if outcome.remainingIDs.contains(id) { item.message = "Still on the NAS" }
            else if outcome.uncheckedIDs.contains(id) { item.message = "Could not be checked" }
            else { return nil }
            return item
        }
    }
}

/// A pending permanent deletion of the browser selection.
struct ItemDeletion: Identifiable {
    let id = UUID()
    var count: Int
    /// The files deleted, which exceed `count` when selected stacks hide members.
    var fileCount = 0
    let collection: PhotoCollectionDescriptor
    var selection: ResolvedPhotoSelection?
    var loading = true
}
