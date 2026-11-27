import Foundation
import SynologyAPI

struct CollectionIndexJobKey: Hashable, Sendable {
    let kind: CollectionIndexKind
    let space: PhotoSpace
}

extension CachedPhotosRepository {
    /// People, Subjects, Tags or Places for a space, cached-first and validated once per run.
    public func collectionIndex(_ kind: CollectionIndexKind, space: PhotoSpace) -> AsyncStream<ResourceEvent<[CollectionIndexEntry]>> {
        metadataIndex(key: CollectionIndexJobKey(kind: kind, space: space), space: space, name: kind.displayName,
                      guardsPeopleMutations: kind == .person, jobs: \.collectionIndexJobs,
            cached: { try await $0.metadataCollectionIndex(kind, namespace: $1) },
            fetch: { try await $0.collectionIndex(kind, space: space) },
            persist: { try await $0.storeMetadataCollectionIndex(kind, $2, namespace: $1, currentRun: $3, admission: $4) })
    }

    /// The name of a Geocoding place from the space's place index: the cached index when it
    /// lists the place, otherwise the verified one. Nil when unknown or unavailable.
    public func placeName(_ id: Int64, space: PhotoSpace) async -> String? {
        for await event in collectionIndex(.place, space: space) {
            guard case .value(let entries, let verified) = event else { return nil }
            if let entry = entries.first(where: { $0.id == id }) { return entry.name }
            if verified { return nil }
        }
        return nil
    }
}

extension CollectionIndexKind {
    var displayName: String {
        switch self {
        case .person: "People"
        case .subject: "Subjects"
        case .tag: "Tags"
        case .place: "Places"
        }
    }
}
