import Foundation
import SynologyAPI

/// Resolves items from only the required verified pages.
public struct SelectionItemResolver: Sendable {
    private let repository: CachedPhotosRepository

    public init(repository: CachedPhotosRepository) { self.repository = repository }

    public func resolve(_ selection: PhotoSelectionSnapshot) async -> [PhotoItem]? {
        await resolveWithReceipt(selection)?.items
    }

    /// How often a selection follows its items to a newer library filter registration. A filter
    /// re-registers as its scan grows, so this bounds retries while the scan keeps moving.
    private static let rebaseLimit = 3

    public func resolveWithReceipt(_ selection: PhotoSelectionSnapshot) async -> ResolvedPhotoSelection? {
        await resolveWithReceipt(selection, rebases: Self.rebaseLimit)
    }

    private func resolveWithReceipt(_ selection: PhotoSelectionSnapshot, rebases: Int) async -> ResolvedPhotoSelection? {
        defer { selection.retention?.release() }
        let collection = selection.collection
        let snapshot = selection.timeline
        let selectedOrdinals = selection.selectedOrdinals
        guard !selectedOrdinals.isEmpty else { return nil }
        let index = LibraryIndex(snapshot: snapshot)
        let authority: PhotoSelectionAuthority
        if let captured = selection.authority { authority = captured }
        else {
            guard !collection.isMapFilter, !collection.isLibraryFilter,
                  let captured = await repository.selectionAuthority(collection: collection, snapshot: snapshot) else {
                return refused(selection, await repository.selectionRefusal(nil, collection: collection, fingerprint: index.fingerprint))
            }
            authority = captured
        }
        guard await repository.selectionAuthorityMatches(authority, collection: collection, fingerprint: index.fingerprint),
              let lease = await repository.beginSelectionLease(authority) else {
            guard let next = await rebased(selection, rebases: rebases) else {
                return refused(selection, await repository.selectionRefusal(authority, collection: collection, fingerprint: index.fingerprint))
            }
            selection.retention?.release()
            return await resolveWithReceipt(next, rebases: rebases - 1)
        }
        let result = await resolve(selection, authority: authority, index: index)
        // Rebased before the lease ends, so the filter stays registered meanwhile.
        let next = result == nil ? await rebased(selection, rebases: rebases) : nil
        selection.retention?.release()
        await repository.endSelectionLease(lease)
        if let next { return await resolveWithReceipt(next, rebases: rebases - 1) }
        return result
    }

    /// Logs why the selection could not be verified; callers only learn that it failed.
    private func refused(_ selection: PhotoSelectionSnapshot, _ reason: String) -> ResolvedPhotoSelection? {
        SynologyDiagnostics.metadata.info("Selection refused \(MetadataLog.collection(selection.collection), privacy: .public) items=\(selection.selectedOrdinals.count, privacy: .public): \(reason, privacy: .public)")
        return nil
    }

    private func rebased(_ selection: PhotoSelectionSnapshot, rebases: Int) async -> PhotoSelectionSnapshot? {
        guard rebases > 0, !Task.isCancelled else { return nil }
        return await repository.rebasedLibraryFilterSelection(selection)
    }

    private func resolve(_ selection: PhotoSelectionSnapshot, authority: PhotoSelectionAuthority, index: LibraryIndex) async -> ResolvedPhotoSelection? {
        let collection = selection.collection
        let selectedOrdinals = selection.selectedOrdinals
        let knownItemIDsByOrdinal = selection.knownItemIDsByOrdinal
        let expectedTimelineFingerprint = selection.timelineFingerprint
        guard expectedTimelineFingerprint == index.fingerprint else { return refused(selection, "captured in another timeline") }
        let locations = selectedOrdinals.compactMap { index.location(forOrdinal: $0) }
        guard locations.count == selectedOrdinals.count else { return refused(selection, "position outside the timeline") }
        var grouped: [Int: [LibraryIndex.Location]] = [:]
        for location in locations { grouped[location.sectionIndex, default: []].append(location) }
        var resolvedByOrdinal: [Int: PhotoItem] = [:]
        var revisions: [Int: UInt64] = [:]
        let sectionIndices = grouped.keys.sorted()
        for start in stride(from: 0, to: sectionIndices.count, by: 2) {
            guard !Task.isCancelled else { return refused(selection, "cancelled") }
            let chunk = Array(sectionIndices[start..<min(start + 2, sectionIndices.count)])
            let results = await withTaskGroup(of: (Int, PhotoPageSnapshot?).self) { group in
                for sectionIndex in chunk {
                    let section = index.sections[sectionIndex]
                    let selectedOffsets = (grouped[sectionIndex] ?? []).map(\.pageOffset)
                    group.addTask {
                        var verified: PhotoPageSnapshot?
                        var initialIDs: [Int: Int64] = [:]
                        for await event in await repository.page(section, collection: collection,
                                                                 allowNetwork: true, priority: .prefetch) {
                            if case .value(let items, _) = event {
                                for offset in selectedOffsets {
                                    guard let slot = items.slot(at: offset) else { continue }
                                    if let initial = initialIDs[offset], initial != slot.itemID { return (sectionIndex, nil) }
                                    initialIDs[offset] = slot.itemID
                                }
                                if selectedOffsets.allSatisfy({ items.slot(at: $0)?.verified == true }) { return (sectionIndex, items) }
                                verified = items
                            }
                            if case .failure = event { return (sectionIndex, nil) }
                        }
                        return (sectionIndex, verified)
                    }
                }
                var values: [(Int, PhotoPageSnapshot?)] = []
                for await value in group { values.append(value) }
                return values
            }
            for (sectionIndex, items) in results {
                guard let items else { return refused(selection, "page unreadable or changed while reading") }
                revisions[sectionIndex] = items.membershipRevision
                for location in grouped[sectionIndex] ?? [] {
                    guard let slot = items.slot(at: location.pageOffset), slot.verified, let item = slot.item else {
                        return refused(selection, "photo not verified")
                    }
                    if let known = knownItemIDsByOrdinal[location.ordinal], known != item.id {
                        return refused(selection, "another photo at the position")
                    }
                    resolvedByOrdinal[location.ordinal] = item
                }
            }
        }
        // Validate filtered membership against the exact selected source slots.
        guard let sourceChecks = await repository.selectionSourceChecks(authority, locations: locations),
              let sourcePages = await repository.readSelectionSourceChecks(sourceChecks.checks) else {
            return refused(selection, "filter source or stack file not verified")
        }
        var proofs: [SelectionMembershipProof] = []
        var sourceItems: [Int64: PhotoItem] = [:]
        for (check, verified) in sourcePages {
            for (offset, _) in check.offsetsAndIDs {
                if let item = verified.slot(at: offset)?.item { sourceItems[item.id] = item }
            }
            if !check.collection.isMapFilter && !check.collection.isLibraryFilter {
                proofs.append(SelectionMembershipProof(address: verified.address, revision: verified.membershipRevision,
                                                       offsetsAndIDs: check.offsetsAndIDs))
            }
        }
        // Re-read only selected pages after all asynchronous work. A same-shape
        // membership replacement must not turn earlier ordinal results into a write.
        for sectionIndex in sectionIndices {
            var latest: PhotoPageSnapshot?
            for await event in await repository.page(index.sections[sectionIndex], collection: collection, allowNetwork: false) {
                if case .value(let page, _) = event { latest = page }
            }
            guard let latest, latest.membershipRevision == revisions[sectionIndex] else {
                return refused(selection, "page changed while resolving")
            }
            var offsetsAndIDs: [(Int, Int64)] = []
            for location in grouped[sectionIndex] ?? [] {
                guard let slot = latest.slot(at: location.pageOffset), slot.verified,
                      slot.itemID == resolvedByOrdinal[location.ordinal]?.id else {
                    return refused(selection, "page changed while resolving")
                }
                offsetsAndIDs.append((location.pageOffset, slot.itemID))
            }
            if !collection.isMapFilter && !collection.isLibraryFilter {
                proofs.append(SelectionMembershipProof(address: latest.address, revision: latest.membershipRevision,
                                                       offsetsAndIDs: offsetsAndIDs))
            }
        }
        guard await repository.verifySelectionFence(authority, proofs: proofs),
              let current = await repository.latestTimelineSnapshot(collection: collection),
              current.fingerprint == index.fingerprint else { return refused(selection, "membership changed while resolving") }
        let items = selectedOrdinals.compactMap { resolvedByOrdinal[$0] }
        guard items.count == selectedOrdinals.count && !Task.isCancelled else { return refused(selection, "cancelled") }
        var stackMembers: [Int64: [PhotoItem]] = [:]
        for (shownID, memberIDs) in sourceChecks.stackMemberIDs {
            let members = memberIDs.compactMap { sourceItems[$0] }
            guard members.count == memberIDs.count else { return refused(selection, "stack file missing") }
            stackMembers[shownID] = members
        }
        return ResolvedPhotoSelection(items: items, stackMembers: stackMembers, selection: selection,
                                      authority: authority, proofs: proofs)
    }
}
