import Foundation
import SynologyAPI

/// Opaque identity of the collection state displayed when a selection was captured.
public struct PhotoSelectionAuthority: Sendable, Equatable {
    fileprivate let collection: PhotoCollectionDescriptor
    fileprivate let fingerprint: String
    fileprivate let epoch: UInt64
    fileprivate let mutationEpoch: UInt64
    fileprivate let registrationID: UUID?
    fileprivate let source: PhotoCollectionDescriptor?
    fileprivate let sourceRegistrationID: UUID?
    fileprivate let sourceMutationEpoch: UInt64
    /// The library filter registration shown at capture, so a selection can follow its items by ID.
    let filterRegistration: LibraryFilterRegistration?
    fileprivate let retentions: [SelectionRegistrationRetention]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.collection == rhs.collection && lhs.fingerprint == rhs.fingerprint && lhs.epoch == rhs.epoch &&
        lhs.mutationEpoch == rhs.mutationEpoch && lhs.registrationID == rhs.registrationID &&
        lhs.source == rhs.source && lhs.sourceRegistrationID == rhs.sourceRegistrationID &&
        lhs.sourceMutationEpoch == rhs.sourceMutationEpoch
    }

    var originatingCollection: PhotoCollectionDescriptor { source ?? collection }

    func retain() -> SelectionSnapshotRetention { SelectionSnapshotRetention(retentions) }
}

/// A resolved selection and its repository-owned membership evidence.
public struct ResolvedPhotoSelection: Sendable {
    /// The selected items, in the order of the selected ordinals.
    public let items: [PhotoItem]
    /// The verified hidden members of each selected stack, by the selected item's ID.
    public let stackMembers: [Int64: [PhotoItem]]
    /// The fingerprint of the timeline the items were resolved in, which differs from the
    /// requested selection's when the selection followed its items to a newer filter registration.
    public let timelineFingerprint: String
    let authority: PhotoSelectionAuthority
    let proofs: [SelectionMembershipProof]
    private let timeline: TimelineSnapshot
    private let selectedOrdinals: IndexSet
    private let retention: SelectionSnapshotRetention

    init(items: [PhotoItem], stackMembers: [Int64: [PhotoItem]] = [:], selection: PhotoSelectionSnapshot,
         authority: PhotoSelectionAuthority, proofs: [SelectionMembershipProof]) {
        self.items = items
        self.stackMembers = stackMembers
        self.timelineFingerprint = selection.timelineFingerprint
        self.authority = authority
        self.proofs = proofs
        self.timeline = selection.timeline
        self.selectedOrdinals = selection.selectedOrdinals
        self.retention = authority.retain()
    }

    /// The timeline section of each selected item.
    func sectionsByItemID() -> [Int64: TimelineSection] {
        let index = LibraryIndex(snapshot: timeline)
        var sections: [Int64: TimelineSection] = [:]
        for (ordinal, item) in zip(selectedOrdinals, items) {
            guard let location = index.location(forOrdinal: ordinal) else { continue }
            sections[item.id] = index.sections[location.sectionIndex]
        }
        return sections
    }

    /// Every file the selection stands for: each selected item followed by its stack members.
    public var itemsIncludingStackMembers: [PhotoItem] {
        guard !stackMembers.isEmpty else { return items }
        return items.flatMap { [$0] + (stackMembers[$0.id] ?? []) }
    }
}

struct SelectionMembershipProof: Sendable {
    let address: DayPageAddress
    let revision: UInt64
    let offsetsAndIDs: [(Int, Int64)]
}

extension DiskCache {
    // This actor-isolated read has no suspension points: every selected page is
    // checked against one store state, including same-shaped replacements.
    func verifySelectionMembershipGroups(_ groups: [([SelectionMembershipProof], MetadataNamespace)], currentRun: String) throws -> Bool {
        for (proofs, namespace) in groups {
            guard try verifySelectionMembership(proofs, namespace: namespace, currentRun: currentRun) else { return false }
        }
        return true
    }

    func verifySelectionMembership(_ proofs: [SelectionMembershipProof], namespace: MetadataNamespace, currentRun: String) throws -> Bool {
        for proof in proofs {
            guard let page = try metadataPage(proof.address, namespace: namespace, currentRun: currentRun),
                  page.membershipVerified, page.membershipRevision == proof.revision,
                  proof.offsetsAndIDs.allSatisfy({ offset, id in
                      guard let slot = page.slot(at: offset) else { return false }
                      return slot.verified && slot.itemID == id
                  }) else { return false }
        }
        return true
    }
}

extension CachedPhotosRepository {
    /// Obtain this with the displayed timeline, not later when starting an operation.
    public func selectionAuthority(collection: PhotoCollectionDescriptor, snapshot: TimelineSnapshot) -> PhotoSelectionAuthority? {
        let fingerprint = snapshot.fingerprint
        guard !metadata.resetInProgress, let current = metadata.latestTimelines[collection],
              current.fingerprint == fingerprint else { return nil }
        let filter = collection.libraryFilterID.flatMap { metadata.sessions.libraryFilters[$0] }
        let map = collection.mapFilterID.flatMap { metadata.sessions.mapFilters[$0] }
        if collection.isLibraryFilter && filter == nil { return nil }
        if collection.isMapFilter && map == nil { return nil }
        let source = filter?.registration.sourceCollection
        let sourceID = source?.mapFilterID.flatMap { metadata.sessions.mapFilters[$0]?.registrationID }
        if source?.isMapFilter == true && sourceID == nil { return nil }
        return PhotoSelectionAuthority(collection: collection, fingerprint: fingerprint,
            epoch: metadata.admissionEpoch, mutationEpoch: metadata.mutationEpochs[collection, default: 0],
            registrationID: filter?.registrationID ?? map?.registrationID, source: source,
            sourceRegistrationID: sourceID, sourceMutationEpoch: source.map { metadata.mutationEpochs[$0, default: 0] } ?? 0,
            filterRegistration: filter?.registration,
            retentions: [metadata.sessions.selectionRetentions[collection], source.flatMap { metadata.sessions.selectionRetentions[$0] }].compactMap { $0 })
    }

    /// The selection captured again against its library filter's current registration, when only a
    /// re-registration made it stale, as while the filter's scan grows. Nil after a reset or mutation,
    /// or unless every selected item is still shown with the same hidden stack members.
    func rebasedLibraryFilterSelection(_ selection: PhotoSelectionSnapshot) -> PhotoSelectionSnapshot? {
        let collection = selection.collection
        guard collection.isLibraryFilter, let captured = selection.authority, captured.collection == collection,
              let old = captured.filterRegistration, !selectionAuthorityIsCurrent(captured),
              selection.timeline.fingerprint == captured.fingerprint, selection.timelineFingerprint == captured.fingerprint,
              let timeline = metadata.latestTimelines[collection],
              let current = selectionAuthority(collection: collection, snapshot: timeline),
              let new = current.filterRegistration, selectionAuthorityIsCurrent(current),
              current.epoch == captured.epoch, current.mutationEpoch == captured.mutationEpoch,
              current.source == captured.source, current.sourceRegistrationID == captured.sourceRegistrationID,
              current.sourceMutationEpoch == captured.sourceMutationEpoch else { return nil }
        let oldIndex = LibraryIndex(snapshot: selection.timeline)
        let newIndex = LibraryIndex(snapshot: timeline)
        // A shown item keeps its capture day, so only that day's sections are searched.
        func ordinal(of itemID: Int64, day: String) -> Int? {
            for sectionIndex in newIndex.sectionIndices(forDay: day) where new.referencesBySection.indices.contains(sectionIndex) {
                if let offset = new.referencesBySection[sectionIndex].firstIndex(where: { $0.itemID == itemID }) {
                    return newIndex.ordinal(sectionIndex: sectionIndex, pageOffset: offset)
                }
            }
            return nil
        }
        var ordinals = IndexSet()
        var known: [Int: Int64] = [:]
        for selected in selection.selectedOrdinals {
            guard let location = oldIndex.location(forOrdinal: selected),
                  old.referencesBySection.indices.contains(location.sectionIndex),
                  old.referencesBySection[location.sectionIndex].indices.contains(location.pageOffset) else { return nil }
            let itemID = old.referencesBySection[location.sectionIndex][location.pageOffset].itemID
            guard selection.knownItemIDsByOrdinal[selected].map({ $0 == itemID }) ?? true,
                  new.stackMembers[itemID]?.map(\.itemID) == old.stackMembers[itemID]?.map(\.itemID),
                  let moved = ordinal(of: itemID, day: location.dayID) else { return nil }
            ordinals.insert(moved)
            known[moved] = itemID
        }
        guard ordinals.count == selection.selectedOrdinals.count else { return nil }
        return PhotoSelectionSnapshot(collection: collection, timeline: timeline, timelineFingerprint: newIndex.fingerprint,
                                      selectedOrdinals: ordinals, knownItemIDsByOrdinal: known, authority: current)
    }

    func verifySelectionFence(_ authority: PhotoSelectionAuthority, proofs: [SelectionMembershipProof]) async -> Bool {
        guard selectionAuthorityIsCurrent(authority), !Task.isCancelled else { return false }
        let valid = (try? await store.verifySelectionMembership(proofs, namespace: metadataNamespace(for: authority.originatingCollection), currentRun: runID)) == true
        return valid && !Task.isCancelled && selectionAuthorityIsCurrent(authority)
    }

    func verifySelectionFences(_ first: PhotoSelectionAuthority, proofs: [SelectionMembershipProof],
                               _ second: PhotoSelectionAuthority, proofs otherProofs: [SelectionMembershipProof]) async -> Bool {
        guard selectionAuthorityIsCurrent(first), selectionAuthorityIsCurrent(second), !Task.isCancelled else { return false }
        let valid = (try? await store.verifySelectionMembershipGroups([
            (proofs, metadataNamespace(for: first.originatingCollection)),
            (otherProofs, metadataNamespace(for: second.originatingCollection))
        ], currentRun: runID)) == true
        return valid && !Task.isCancelled && selectionAuthorityIsCurrent(first) && selectionAuthorityIsCurrent(second)
    }

    func selectionAuthorityMatches(_ authority: PhotoSelectionAuthority, collection: PhotoCollectionDescriptor, fingerprint: String) -> Bool {
        authority.collection == collection && authority.fingerprint == fingerprint && selectionAuthorityIsCurrent(authority)
    }

    func selectionAuthorityIsCurrent(_ authority: PhotoSelectionAuthority) -> Bool {
        guard let current = selectionAuthority(collection: authority.collection,
                                                snapshot: metadata.latestTimelines[authority.collection] ?? TimelineSnapshot(sections: [])),
              current == authority else { return false }
        if let source = authority.source, let filterID = authority.collection.libraryFilterID,
           let filter = metadata.sessions.libraryFilters[filterID] {
            guard let timeline = metadata.latestTimelines[source],
                  timeline.fingerprint == filter.registration.sourceFingerprint else { return false }
        }
        return true
    }

    /// Why a selection captured with `authority` in a timeline is refused, for the log.
    func selectionRefusal(_ authority: PhotoSelectionAuthority?, collection: PhotoCollectionDescriptor, fingerprint: String) -> String {
        if metadata.resetInProgress { return "metadata reset in progress" }
        guard let current = metadata.latestTimelines[collection] else { return "no current timeline" }
        if current.fingerprint != fingerprint { return "timeline changed" }
        guard let authority else { return "no captured authority" }
        if authority.collection != collection || authority.fingerprint != fingerprint { return "authority of another timeline" }
        if authority.epoch != metadata.admissionEpoch { return "captured before a metadata reset" }
        if authority.mutationEpoch != metadata.mutationEpochs[collection, default: 0] { return "collection written since capture" }
        return "filter registration or its source changed"
    }

    struct SelectionSourceCheck: Sendable {
        let collection: PhotoCollectionDescriptor
        let section: TimelineSection
        let offsetsAndIDs: [(Int, Int64)]
    }

    struct SelectionSourceChecks: Sendable {
        let checks: [SelectionSourceCheck]
        /// Hidden stack member IDs, by the ID of the item shown for the stack.
        let stackMemberIDs: [Int64: [Int64]]
        static let none = SelectionSourceChecks(checks: [], stackMemberIDs: [:])
    }

    /// The source slots that prove a filtered selection, its stacks' hidden members included.
    /// Nil when the authority is stale or a slot is not verified.
    func selectionSourceChecks(_ authority: PhotoSelectionAuthority, locations: [LibraryIndex.Location]) -> SelectionSourceChecks? {
        guard selectionAuthorityIsCurrent(authority) else { return nil }
        guard let filterID = authority.collection.libraryFilterID,
              let state = metadata.sessions.libraryFilters[filterID] else { return SelectionSourceChecks.none }
        let source = state.registration.sourceCollection
        guard let sourceTimeline = metadata.latestTimelines[source] else { return nil }
        var grouped: [Int: [(Int, Int64)]] = [:]
        var stackMemberIDs: [Int64: [Int64]] = [:]
        func add(_ reference: LibraryFilterReference) -> Bool {
            guard reference.sourceVerified, sourceTimeline.sections.indices.contains(reference.sourceSectionIndex) else { return false }
            grouped[reference.sourceSectionIndex, default: []].append((reference.sourcePageOffset, reference.itemID))
            return true
        }
        for location in locations {
            guard state.registration.referencesBySection.indices.contains(location.sectionIndex),
                  state.registration.referencesBySection[location.sectionIndex].indices.contains(location.pageOffset) else { return nil }
            let reference = state.registration.referencesBySection[location.sectionIndex][location.pageOffset]
            guard add(reference) else { return nil }
            if let members = state.registration.stackMembers[reference.itemID] {
                guard members.allSatisfy(add) else { return nil }
                stackMemberIDs[reference.itemID] = members.map(\.itemID)
            }
        }
        let checks = grouped.keys.sorted().map { SelectionSourceCheck(collection: source, section: sourceTimeline.sections[$0], offsetsAndIDs: grouped[$0]!) }
        return SelectionSourceChecks(checks: checks, stackMemberIDs: stackMemberIDs)
    }

    /// The source slots of one shown item's hidden stack members in a stacked view; empty
    /// checks without members, nil when a member is not verified.
    func stackMemberSourceChecks(of itemID: Int64, in collection: PhotoCollectionDescriptor) -> SelectionSourceChecks? {
        guard let filterID = collection.libraryFilterID, let state = metadata.sessions.libraryFilters[filterID],
              let members = state.registration.stackMembers[itemID] else { return SelectionSourceChecks.none }
        let source = state.registration.sourceCollection
        guard let sourceTimeline = metadata.latestTimelines[source],
              sourceTimeline.fingerprint == state.registration.sourceFingerprint else { return nil }
        var grouped: [Int: [(Int, Int64)]] = [:]
        for member in members {
            guard member.sourceVerified, sourceTimeline.sections.indices.contains(member.sourceSectionIndex) else { return nil }
            grouped[member.sourceSectionIndex, default: []].append((member.sourcePageOffset, member.itemID))
        }
        let checks = grouped.keys.sorted().map { SelectionSourceCheck(collection: source, section: sourceTimeline.sections[$0], offsetsAndIDs: grouped[$0]!) }
        return SelectionSourceChecks(checks: checks, stackMemberIDs: [itemID: members.map(\.itemID)])
    }

    /// False when `collection` is a stacked view that does not show the item now, or a filter that is gone.
    func stackedViewShows(_ itemID: Int64, in collection: PhotoCollectionDescriptor) -> Bool {
        guard let filterID = collection.libraryFilterID else { return true }
        guard let registration = metadata.sessions.libraryFilters[filterID]?.registration else { return false }
        return registration.filter.stacking == nil ||
            registration.referencesBySection.contains { $0.contains { $0.itemID == itemID } }
    }

    /// Reads each check's source page until its slots are verified and hold the expected items.
    /// Nil on a failure, a changed slot or cancellation.
    func readSelectionSourceChecks(_ checks: [SelectionSourceCheck]) async -> [(SelectionSourceCheck, PhotoPageSnapshot)]? {
        var result: [(SelectionSourceCheck, PhotoPageSnapshot)] = []
        for check in checks {
            var verified: PhotoPageSnapshot?
            for await event in page(check.section, collection: check.collection, allowNetwork: true, priority: .prefetch) {
                if case .value(let page, _) = event,
                   check.offsetsAndIDs.allSatisfy({ offset, id in
                       guard let slot = page.slot(at: offset) else { return false }
                       return slot.verified && slot.itemID == id
                   }) { verified = page; break }
                if case .failure = event { return nil }
            }
            guard let verified, !Task.isCancelled else { return nil }
            result.append((check, verified))
        }
        return result
    }

    func beginSelectionLease(_ authority: PhotoSelectionAuthority) -> UUID? {
        guard selectionAuthorityIsCurrent(authority) else { return nil }
        let id = UUID()
        var descriptors: Set<PhotoCollectionDescriptor> = [authority.collection]
        if let source = authority.source { descriptors.insert(source) }
        metadata.sessions.selectionLeases[id] = descriptors
        return id
    }

    func endSelectionLease(_ id: UUID) {
        guard let descriptors = metadata.sessions.selectionLeases.removeValue(forKey: id) else { return }
        for descriptor in descriptors where metadata.sessions.deferredUnregisters.contains(descriptor) {
            guard metadata.sessions.selectionRetentions[descriptor]?.isRetained != true,
                  !metadata.sessions.selectionLeases.values.contains(where: { $0.contains(descriptor) }) else { continue }
            metadata.sessions.deferredUnregisters.remove(descriptor)
            if descriptor.isMapFilter { removeMapFilter(descriptor) }
            if descriptor.isLibraryFilter { removeLibraryFilter(descriptor) }
        }
    }

    func installSelectionRetention(_ descriptor: PhotoCollectionDescriptor) {
        metadata.sessions.selectionRetentions[descriptor] = SelectionRegistrationRetention { [weak self] in
            Task { await self?.finishDeferredSelectionUnregister(descriptor) }
        }
    }

    func finishDeferredSelectionUnregister(_ descriptor: PhotoCollectionDescriptor) {
        guard metadata.sessions.deferredUnregisters.contains(descriptor),
              metadata.sessions.selectionRetentions[descriptor]?.isRetained != true,
              !metadata.sessions.selectionLeases.values.contains(where: { $0.contains(descriptor) }) else { return }
        metadata.sessions.deferredUnregisters.remove(descriptor)
        if descriptor.isMapFilter { removeMapFilter(descriptor) }
        if descriptor.isLibraryFilter { removeLibraryFilter(descriptor) }
    }

    func deferSelectionUnregister(_ descriptor: PhotoCollectionDescriptor) -> Bool {
        guard metadata.sessions.selectionRetentions[descriptor]?.isRetained == true || metadata.sessions.selectionLeases.values.contains(where: { $0.contains(descriptor) }) else { return false }
        metadata.sessions.deferredUnregisters.insert(descriptor)
        return true
    }
}

/// Synchronous pin used to transfer a displayed registration into an accepted job.
final class SelectionRegistrationRetention: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let onEmpty: @Sendable () -> Void
    init(onEmpty: @escaping @Sendable () -> Void) { self.onEmpty = onEmpty }
    var isRetained: Bool { lock.lock(); defer { lock.unlock() }; return count > 0 }
    func retain() { lock.lock(); count += 1; lock.unlock() }
    func release() {
        lock.lock(); count -= 1; let empty = count == 0; lock.unlock()
        if empty { onEmpty() }
    }
}

final class SelectionSnapshotRetention: @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [SelectionRegistrationRetention]
    init(_ handles: [SelectionRegistrationRetention]) {
        self.handles = handles
        for handle in handles { handle.retain() }
    }
    func release() {
        lock.lock(); let old = handles; handles = []; lock.unlock()
        for handle in old { handle.release() }
    }
    deinit { release() }
}
