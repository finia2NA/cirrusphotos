import Foundation
import SynologyAPI

// Actor-isolated favorites coordination; task identities remain owned by the session.
extension PhotoViewerSession {
    /// Toggles the current item's favorite. Returns the write's result, or nil when none started,
    /// such as when the current item is no longer `expectedID`.
    @discardableResult
    public func toggleFavorite(expecting expectedID: Int64? = nil) async -> Result<Void, any Error>? {
        guard supportsItemActions else { return nil }
        guard !closed, allowNetwork, metadataVerified, let item = currentItem,
              expectedID == nil || expectedID == item.id, !pendingFavoriteIDs.contains(item.id) else { return nil }
        let itemID = item.id
        pendingFavoriteIDs.insert(itemID)
        favoriteFailures.removeValue(forKey: itemID)
        publish()
        let section = index.sections[desired.sectionIndex]
        let target = !item.isFavorite
        let previousPlaylistEntry = playlist.entry(for: itemID)
        if collection.favoriteOnly,
           let slice = index.slices(inSection: desired.sectionIndex)
            .first(where: { $0.pageRange.contains(desired.pageOffset) }) {
            let dayOffset = slice.dayRange.lowerBound + desired.pageOffset - slice.pageRange.lowerBound
            playlist.record(item: item, dayID: slice.dayID, dayOffset: dayOffset,
                            isFavorite: target)
            playlistDidChange()
        }
        applyFavorite(itemID: itemID, value: target)
        let result: Result<Void, any Error>
        do {
            try await repository.setFavorite(itemID: itemID, item: item, in: section,
                                              collection: collection, to: target)
            if collection.favoriteOnly {
                playlist.commit(itemID: itemID, isFavorite: target)
                // Any transient page request started while the write was pending used
                // the prior server-membership translation and must not publish after
                // the filtered endpoint changes.
                playlistDidChange()
            }
            result = .success(())
        } catch {
            if collection.favoriteOnly {
                playlist.restore(previousPlaylistEntry, itemID: itemID)
                playlistDidChange()
            }
            applyFavorite(itemID: itemID, value: item.isFavorite)
            favoriteFailures[itemID] = (target, error.localizedDescription)
            result = .failure(error)
        }
        // Reads that started during the write may predate its result.
        favoriteRevision &+= 1
        favoriteValues[itemID]?.revision = favoriteRevision
        pendingFavoriteIDs.remove(itemID)
        publish()
        return result
    }

    func reconstructPlaylistPage(_ live: [PhotoItem], plan: ViewerPlaylist.PagePlan,
                                         playlistRevision expectedRevision: UInt64) -> [PhotoItem]? {
        guard expectedRevision == playlistRevision else { return nil }
        return applyingFavorites(playlist.reconstruct(live, using: plan))
    }

    func playlistDidChange() {
        playlistRevision &+= 1
        metadata.cancelJobs()
        ensurePage(desired.sectionIndex, visible: true)
        scheduleThumbnailNeighbors()
    }

    func applyingFavorite(_ item: PhotoItem) -> PhotoItem {
        guard supportsItemActions else { return item }
        guard let value = favoriteValues[item.id]?.value else { return item }
        return item.withFavorite(value)
    }

    func applyingFavorites(_ items: [PhotoItem]) -> [PhotoItem] { items.map(applyingFavorite) }

    /// Takes over the hearts of a verified page whose read started at `revision`, except those
    /// changed since or being written.
    func adoptFavorites(_ slots: [PhotoItemSlot], readAt revision: UInt64) {
        for slot in slots where slot.verified && !pendingFavoriteIDs.contains(slot.itemID) {
            guard let item = slot.item, let known = favoriteValues[slot.itemID], known.revision <= revision else { continue }
            favoriteValues[slot.itemID]?.value = item.isFavorite
        }
    }

    /// Ends the errors of failed writes whose value another surface has meanwhile set.
    func clearFavoriteFailures(confirmed values: [Int64: Bool]) {
        let resolved = favoriteFailures.filter { values[$0.key] == $0.value.target }.keys
        guard !resolved.isEmpty else { return }
        for itemID in resolved { favoriteFailures.removeValue(forKey: itemID) }
        publish()
    }

    func applyFavorites(_ values: [Int64: Bool]) {
        guard supportsItemActions else { return }
        favoriteRevision &+= 1
        for (itemID, value) in values {
            favoriteValues[itemID] = (value, favoriteRevision)
        }
        var pagesChanged = false
        for (section, page) in metadata.pages {
            var modified = false
            let slots = page.slots.map { slot -> PhotoItemSlot in
                guard let item = slot.item, let value = values[item.id], item.isFavorite != value else { return slot }
                modified = true
                return PhotoItemSlot(itemID: slot.itemID, item: item.withFavorite(value), verified: slot.verified)
            }
            if modified {
                metadata.pages[section] = ViewerMetadataWindow.PageEntry(slots: slots, verified: page.verified, membershipVerified: page.membershipVerified)
                pagesChanged = true
            }
        }
        if let current = currentItem, let fav = values[current.id], current.isFavorite != fav {
            currentItem = current.withFavorite(fav)
            publish()
        } else if pagesChanged {
            publish()
        }
    }

    func applyFavorite(itemID: Int64, value: Bool) {
        applyFavorites([itemID: value])
    }
}
