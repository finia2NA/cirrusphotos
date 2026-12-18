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

    /// The name of a Geocoding place from the space's place index: the cached name, then the
    /// verified one. Nil when the verified index does not list the place.
    public func placeNames(_ id: Int64, space: PhotoSpace) -> AsyncStream<String?> {
        let index = collectionIndex(.place, space: space)
        return AsyncStream { continuation in
            let task = Task {
                for await event in index {
                    guard case .value(let entries, let verified) = event else { continue }
                    let name = entries.first { $0.id == id }?.name
                    if name != nil || verified { continuation.yield(name) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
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
