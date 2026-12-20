import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    /// Supersedes admitted collection reads without withdrawing cached metadata or filters.
    func supersedeCollectionReads(_ collection: PhotoCollectionDescriptor) {
        metadata.mutationEpochs[collection, default: 0] &+= 1
        metadata.timelineJobs.removeValue(forKey: collection)?.task.cancel()
        metadata.collectionRecoveries.removeValue(forKey: collection)?.task.cancel()
    }

    /// Album and People writes also withdraw the filters derived from the changing membership.
    func invalidateCollectionMutationMemory(_ collection: PhotoCollectionDescriptor) {
        supersedeCollectionReads(collection)
        let filters = metadata.sessions.libraryFilters.values
            .filter { $0.registration.sourceCollection == collection }.map { $0.registration.descriptor }
        for filter in filters {
            removeLibraryFilter(filter)
            metadata.sessions.deferredUnregisters.remove(filter)
        }
    }

    /// Publishes only after the scoped, admission-fenced store invalidation succeeds.
    func invalidateStoredCollection(_ collection: PhotoCollectionDescriptor, days: Set<CaptureDay>? = nil) async throws {
        let namespace = metadataNamespace(for: collection)
        let admission = try await store.metadataAdmission(namespace)
        try await store.invalidateMetadataCollection(CollectionKey(namespace: namespace, collection: collection), days: days, admission: admission)
        publishMetadataInvalidation(collection: collection)
    }
}
