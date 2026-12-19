import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    /// Reads each space's change feed now and withdraws this run's validation of what the
    /// feeds do not cover (collection catalogs and album, folder and summary lists), so
    /// the next read of each fetches it again. Nothing is reset: feed changes reach open
    /// views through the usual per-day invalidation, and consumers re-subscribe to merge
    /// re-read lists over what they show. Folder validation is always withdrawn because
    /// folders have no feed and folder-only Shared Space may have no cursor.
    public func refreshMetadata() async throws {
        try await initializeMetadataEngine()
        cancelSharedReadsForRefresh()
        for space in PhotoSpace.allCases {
            let namespace = metadataNamespace(for: space)
            try await store.withdrawFolderValidation(namespace: namespace, admission: store.metadataAdmission(namespace))
        }
        var reconciled: [PhotoSpace] = []
        var withoutFeed: [PhotoSpace] = []
        var failure: (any Error)?
        for space in PhotoSpace.allCases {
            // Without a cursor there is no feed to continue, and reading it would start a full
            // import of an unused space. What a space with a rejected feed cached is still withdrawn.
            if space != .personal {
                guard let state = try? await store.metadataState(metadataNamespace(for: space)) else { continue }
                if state.cursor == nil { withoutFeed.append(space); continue }
            }
            do {
                try await reconcileMetadataSource(space: space, force: true)
                reconciled.append(space)
            } catch {
                if failure == nil { failure = error }
            }
        }
        if reconciled.isEmpty {
            if let failure { throw failure }
            return
        }
        for space in reconciled + withoutFeed {
            let namespace = metadataNamespace(for: space)
            let admission = try await store.metadataAdmission(namespace)
            try await store.withdrawSummaryValidation(namespace: namespace, admission: admission)
        }
        if let failure { throw failure }
    }

    /// An answer already on its way can predate a change on the NAS, so it must not validate
    /// what Refresh withdraws. Timeline, album list and index readers read again by themselves;
    /// folder readers end, and their views reload.
    private func cancelSharedReadsForRefresh() {
        metadata.refreshRevision &+= 1
        for job in metadata.folderJobs.values { job.task.cancel() }
        metadata.folderJobs.removeAll()
        for job in metadata.collectionIndexJobs.values { job.task.cancel() }
        metadata.collectionIndexJobs.removeAll()
        for job in metadata.timelineJobs.values { job.task.cancel() }
        metadata.timelineJobs.removeAll()
        metadata.albums.listJob?.task.cancel()
        metadata.albums.listJob = nil
    }
}
