import Foundation
import SynologyAPI

/// Ratings and tags. Both are per-item server fields. An accepted write shows its expected
/// result at once; the authoritative read of the affected items then replaces the cached
/// rating and tags.
extension CachedPhotosRepository {
    /// Creates a tag, or returns the existing tag of that name, in the space that owns
    /// the action's items.
    public func createTag(named name: String, for action: SelectionAnnotationAction) async throws -> PhotoTag {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepositoryError.invalidInput("Enter a tag name.") }
        let space = try await annotationSpace(for: action)
        try await connect()
        let tag = try await client.createTag(name: trimmed, space: space)
        await invalidateTagIndex(space: space)
        return tag
    }

    /// Applies a rating or tag edit to the verified items.
    public func annotate(_ action: SelectionAnnotationAction, edit: PhotoAnnotationEdit) async throws {
        guard !action.itemIDs.isEmpty else { return }
        let space = try await annotationSpace(for: action)
        try await performAnnotation(action, edit: edit, space: space)
    }

    /// Creates the tag if needed, then adds it to the items.
    public func addNewTag(named name: String, to action: SelectionAnnotationAction) async throws {
        guard !action.itemIDs.isEmpty else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepositoryError.invalidInput("Enter a tag name.") }
        let space = try await annotationSpace(for: action)
        try await connect()
        // A rejected change must not leave a new, unused tag behind.
        try checkAnnotationAdmission(action, space: space)
        let tag = try await client.createTag(name: trimmed, space: space)
        await invalidateTagIndex(space: space)
        try await performAnnotation(action, edit: .addTags([tag]), space: space)
    }

    /// The action with the ratings and tags now cached for its items, for an edit whose items were
    /// captured before an earlier edit finished.
    public func withCurrentAnnotations(_ action: SelectionAnnotationAction) async -> SelectionAnnotationAction {
        let source = mediaCollection(for: action.collection)
        guard metadata.initialized, !source.isSessionDerived,
              let details = try? await store.metadataDetails(metadataNamespace(for: source), ids: action.itemIDs, currentRun: runID) else { return action }
        return SelectionAnnotationAction(
            itemIDs: action.itemIDs, collection: action.collection,
            itemsByID: action.itemsByID.mapValues { item in
                details[item.id]?.item.map { item.withAnnotations($0.annotations) } ?? item
            }, expectedTimelineFingerprint: action.expectedTimelineFingerprint)
    }

    private func annotationSpace(for action: SelectionAnnotationAction) async throws -> PhotoSpace {
        let source = mediaCollection(for: action.collection)
        guard source.incomingAlbumIdentity == nil, !source.isSessionDerived else {
            throw RepositoryError.unavailable("Ratings and tags are unavailable for shared album photos.")
        }
        return try await itemActionSpace(itemIDs: action.itemIDs, collection: source)
    }

    /// Rejects a change whose selection is outdated or whose items are already changing.
    @discardableResult
    private func checkAnnotationAdmission(_ action: SelectionAnnotationAction, space: PhotoSpace) throws -> [PhotoItemIdentity] {
        if let expected = action.expectedTimelineFingerprint {
            guard let snapshot = metadata.latestTimelines[action.collection],
                  snapshot.fingerprint == expected else {
                throw RepositoryError.stale("The collection changed before the update. Try again.")
            }
        }
        let identities = action.itemIDs.map { PhotoItemIdentity(scope: .space(space), itemID: $0) }
        guard identities.allSatisfy({ !itemMutations.pendingIDs.contains($0) }) else {
            throw RepositoryError.busy("Another change to one of these photos is in progress.")
        }
        return identities
    }

    private func performAnnotation(_ action: SelectionAnnotationAction, edit: PhotoAnnotationEdit,
                                   space: PhotoSpace) async throws {
        if case .rating(let rating) = edit, !(0...PhotoAnnotations.maximumRating).contains(rating) {
            throw RepositoryError.invalidInput("A rating is between 0 and 5 stars.")
        }
        let identities = try checkAnnotationAdmission(action, space: space)
        let epoch = metadata.admissionEpoch
        itemMutations.pendingIDs.formUnion(identities)
        defer { itemMutations.pendingIDs.subtract(identities) }

        var attemptedWrite = false
        var writeError: (any Error)?
        do {
            try await connect()
            for start in stride(from: 0, to: action.itemIDs.count, by: 100) {
                let chunk = Array(action.itemIDs[start..<min(start + 100, action.itemIDs.count)])
                attemptedWrite = true
                switch edit {
                case .rating(let rating): try await client.setRating(itemIDs: chunk, rating: rating, space: space)
                case .addTags(let tags): try await client.addTags(tags.map(\.id), toItems: chunk, space: space)
                case .removeTags(let tags): try await client.removeTags(tags.map(\.id), fromItems: chunk, space: space)
                }
            }
        } catch {
            writeError = error
        }
        let source = mediaCollection(for: action.collection)
        var scopes: [PhotoContentScope] = [.space(space)]
        if source.albumID != nil { scopes.append(source.contentScope) }
        let expected = writeError == nil ? Self.expectedAnnotations(edit, items: action.itemsByID) : [:]
        var fields: [PhotoItemIdentity: PendingItemFields] = [:]
        for (id, annotations) in expected {
            for scope in scopes { fields[PhotoItemIdentity(scope: scope, itemID: id)] = PendingItemFields(annotations: annotations) }
        }
        // The NAS accepted every chunk: show the result until the read-back replaces it.
        setPending(fields)
        // Even a failed write may have changed some items, so the result is always read back.
        if attemptedWrite {
            let refreshed = try? await lookupAllRotationItems(action.itemIDs, space: space)
            if let refreshed {
                await publishAnnotations(refreshed, previous: action.itemsByID, edit: edit,
                                         collection: action.collection, space: space, epoch: epoch)
            }
            let values = Dictionary(uniqueKeysWithValues: (refreshed ?? []).map { ($0.id, $0.annotations) })
            let restored = refreshed == nil ? action.itemsByID.filter { expected[$0.key] != nil }.mapValues(\.annotations) : [:]
            settlePending(Set(fields.keys), field: .annotations,
                          authoritative: scopes.map { PhotoItemChange(items: [:], annotations: refreshed == nil ? restored : values, scope: $0) })
            if writeError == nil, refreshed == nil {
                throw RepositoryError.unconfirmed("The change was sent but could not be confirmed. Refresh to check.")
            }
        }
        if let writeError { throw writeError }
    }

    /// The ratings and tags a confirmed edit leaves on the known items.
    static func expectedAnnotations(_ edit: PhotoAnnotationEdit, items: [Int64: PhotoItem]) -> [Int64: PhotoAnnotations] {
        items.mapValues { item in
            switch edit {
            case .rating(let rating):
                return PhotoAnnotations(rating: rating, tags: item.tags)
            case .addTags(let tags):
                let present = Set(item.tags.map(\.id))
                return PhotoAnnotations(rating: item.rating, tags: item.tags + tags.filter { !present.contains($0.id) })
            case .removeTags(let tags):
                let removed = Set(tags.map(\.id))
                return PhotoAnnotations(rating: item.rating, tags: item.tags.filter { !removed.contains($0.id) })
            }
        }
    }

    private func publishAnnotations(_ refreshed: [PhotoItem], previous: [Int64: PhotoItem], edit: PhotoAnnotationEdit,
                                    collection: PhotoCollectionDescriptor, space: PhotoSpace, epoch: UInt64) async {
        guard isAdmitted(epoch) else { return }
        let values = Dictionary(uniqueKeysWithValues: refreshed.map { ($0.id, $0.annotations) })
        var changedTags = Set<Int64>()
        if case .addTags(let tags) = edit { changedTags.formUnion(tags.map(\.id)) }
        if case .removeTags(let tags) = edit { changedTags.formUnion(tags.map(\.id)) }
        let source = mediaCollection(for: collection)
        var namespaces = [metadataNamespace(for: space)]
        if source.albumID != nil { namespaces.append(metadataNamespace(for: source)) }
        if metadata.initialized {
            for scoped in namespaces {
                guard let admission = try? await store.metadataAdmission(scoped), isAdmitted(epoch) else { continue }
                try? await store.applyMetadataAnnotations(values, changedTagIDs: changedTags, namespace: scoped, admission: admission)
                await publishDetailReferences(ids: Array(values.keys), namespace: scoped)
            }
            await invalidateAlbumCopies(of: Array(values.keys), space: space, keeping: source.albumID, epoch: epoch)
            publishDerivedPageChanges(ids: Set(values.keys), space: space)
        }
    }

    /// Tells page observers (filters, derived collections) which cached pages list these items.
    private func publishDetailReferences(ids: [Int64], namespace scoped: MetadataNamespace) async {
        let sources = Set(metadata.collectionPageObservers.values.map(\.collection))
            .filter { !$0.isSessionDerived && metadataNamespace(for: $0) == scoped }
        for source in sources {
            guard let references = try? await store.metadataCollectionReferences(scoped, collection: source, ids: ids) else { continue }
            for section in references {
                if let key = CacheKey.page(scope: source.contentScope, namespace: namespace, section: section, collection: source) {
                    publishCollectionPage(key: key)
                }
            }
        }
    }

    /// Other owned albums keep their own copy of each item, which a write in its space outdates.
    /// Album `kept` was patched by the caller.
    func invalidateAlbumCopies(of ids: [Int64], space: PhotoSpace, keeping kept: Int64?, epoch: UInt64) async {
        let scoped = metadataNamespace(for: space)
        guard metadata.initialized, let admission = try? await store.metadataAdmission(scoped), isAdmitted(epoch) else { return }
        try? await store.invalidateMetadataAlbumCopies(scoped, ids: ids, keeping: kept, admission: admission)
    }

    private func invalidateTagIndex(space: PhotoSpace) async {
        guard metadata.initialized else { return }
        let scoped = metadataNamespace(for: space)
        guard let admission = try? await store.metadataAdmission(scoped) else { return }
        try? await store.invalidateMetadataCollectionIndex(.tag, namespace: scoped, admission: admission)
    }
}
