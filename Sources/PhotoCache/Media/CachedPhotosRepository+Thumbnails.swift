import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    /// Preserve album authority for thumbnail requests, including filtered album views.
    private func thumbnailCollection(for collection: PhotoCollectionDescriptor) -> PhotoCollectionDescriptor {
        mediaCollection(for: collection)
    }

    /// Provisional metadata can request cached bytes with allowNetwork=false.
    public func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, allowNetwork: Bool,
                          collection: PhotoCollectionDescriptor,
                          priority: RequestPriority = .visible,
                          cachePurpose: ThumbnailCachePurpose = .library) -> AsyncStream<ResourceEvent<Data>> {
        thumbnail(descriptor, size: size, allowNetwork: allowNetwork, collection: collection,
                  priority: priority, cachePurpose: cachePurpose, cachedLookup: .read)
    }

    /// `cachedLookup` lets a caller that already read the exact cache entry pass it in,
    /// so one cache hit costs a single file read.
    private func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, allowNetwork: Bool,
                           collection: PhotoCollectionDescriptor,
                           priority: RequestPriority,
                           cachePurpose: ThumbnailCachePurpose,
                           cachedLookup: CachedThumbnailLookup) -> AsyncStream<ResourceEvent<Data>> {
        let scope = thumbnailCollection(for: collection)
        let subscriber = UUID()
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
            producer.task = Task {
                guard !scope.isSessionDerived else {
                    continuation.yield(.failure(.stale("The source collection is no longer available.")))
                    continuation.finish()
                    return
                }
                let identity = CacheKey.thumbnailIdentity(scope: scope.contentScope, namespace: namespace, descriptor: descriptor, size: size, collection: scope)
                let key = identity.key
                var cached: CacheEntry?
                switch cachedLookup {
                case .read: cached = try? await store.getThumbnail(identity)
                case .known(let entry): cached = entry
                }
                guard !Task.isCancelled else { continuation.finish(); return }
                // A shared transfer can store its bytes and lose its last subscriber between
                // that lookup and registration, so re-read before starting another download.
                // A job writes the cache before it deregisters, and nothing awaits between this
                // read and `registerImage`, so only a transfer started after this check can repeat.
                if cached == nil, allowNetwork, imageWork.thumbnailJobs[key] == nil {
                    cached = try? await store.getThumbnail(identity)
                    guard !Task.isCancelled else { continuation.finish(); return }
                }
                if cached?.kind == .previewThumbnail, cachePurpose == .library {
                    try? await store.promotePreviewThumbnail(key)
                }
                // The NAS changes cache_key whenever rendition bytes change, so an exact
                // entry is current whenever its descriptor comes from verified metadata.
                if let cached {
                    continuation.yield(.value(cached.data, verified: allowNetwork))
                    continuation.finish()
                    return
                }
                guard allowNetwork else { continuation.finish(); return }
                do {
                    let task = registerImage(descriptor, size: size, key: key, collection: scope,
                                             subscriber: subscriber, priority: priority,
                                             cachePurpose: cachePurpose)
                    let current = try await task.value
                    guard !Task.isCancelled else { continuation.finish(); return }
                    if cachePurpose == .library {
                        try? await store.promotePreviewThumbnail(key)
                    }
                    continuation.yield(.value(current.data, verified: true))
                } catch {
                    if !Task.isCancelled && !(error is CancellationError) &&
                        !(error is NetworkGateError && priority == .prefetch) {
                        continuation.yield(.failure(RepositoryError.record(error, operation: "Thumbnail")))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.task?.cancel()
                Task { await self.releaseImage(key: CacheKey.thumbnail(scope: scope.contentScope, namespace: self.namespace, descriptor: descriptor, size: size, collection: scope), subscriber: subscriber) }
            }
        }
    }

    /// Supplies the best already-cached compatible rendition before resolving the exact
    /// configured size. When the NAS has not made that size (`ame_defect`, `broken`) and
    /// nothing compatible is cached, the nearest ready size is fetched instead.
    public func thumbnailWithFallback(_ descriptor: ThumbnailInfo, size: ThumbnailSize,
                                      allowNetwork: Bool,
                                      collection: PhotoCollectionDescriptor,
                                      priority: RequestPriority = .visible) -> AsyncStream<ResourceEvent<ThumbnailRenditionValue>> {
        let scope = thumbnailCollection(for: collection)
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            producer.task = Task {
                guard !scope.isSessionDerived else {
                    continuation.yield(.failure(.stale("The source collection is no longer available.")))
                    continuation.finish()
                    return
                }
                let exact = CacheKey.thumbnailIdentity(scope: scope.contentScope, namespace: namespace,
                                                       descriptor: descriptor, size: size, collection: scope)
                // Includes waiting for the shared DiskCache actor, unlike "Cache read" inside it.
                let signposter = SynologyDiagnostics.browserSignposts
                let lookup = signposter.beginInterval("Cache lookup", id: signposter.makeSignpostID())
                let exactCached = try? await store.getThumbnail(exact)
                signposter.endInterval("Cache lookup", lookup)
                guard !Task.isCancelled else { continuation.finish(); return }
                var cachedFallback = false
                if exactCached == nil,
                   let fallback = await bestCachedFallback(descriptor, target: size, collection: scope) {
                    cachedFallback = true
                    continuation.yield(.value(
                        ThumbnailRenditionValue(data: fallback.entry.data, size: fallback.size,
                                                isExact: false),
                        verified: allowNetwork
                    ))
                }
                guard !Task.isCancelled else { continuation.finish(); return }
                // A cached compatible rendition is enough when the exact size will never arrive.
                let resolved = exactCached == nil && !descriptor.isReady(size)
                    ? (cachedFallback ? nil : Self.readySubstitute(descriptor, for: size)) : size
                guard let resolved else { continuation.finish(); return }
                for await event in thumbnail(descriptor, size: resolved,
                                             allowNetwork: allowNetwork && descriptor.isReady(resolved),
                                             collection: scope, priority: priority, cachePurpose: .library,
                                             cachedLookup: resolved == size ? .known(exactCached) : .read) {
                    guard !Task.isCancelled else { continuation.finish(); return }
                    switch event {
                    case .value(let data, let verified):
                        continuation.yield(.value(
                            ThumbnailRenditionValue(data: data, size: resolved, isExact: resolved == size),
                            verified: verified
                        ))
                    case .failure(let message):
                        continuation.yield(.failure(message))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in producer.task?.cancel() }
        }
    }

    /// Custom covers have one server rendition and a folder-scoped revision identity.
    public func folderCoverImage(folderID: Int64, cacheKey: String, sequence: Int64,
                                 space: PhotoSpace, allowNetwork: Bool) -> AsyncStream<ResourceEvent<Data>> {
        let key = CacheKey.folderCover(namespace: namespace, space: space, folderID: folderID,
                                      cacheKey: cacheKey, sequence: sequence)
        let subscriber = UUID()
        let producer = StreamProducer()
        return AsyncStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            producer.task = Task {
                var cached = try? await store.get(key)
                if cached == nil, allowNetwork, imageWork.thumbnailJobs[key] == nil {
                    // Match ordinary thumbnails when a preceding shared job just stored and released.
                    cached = try? await store.get(key)
                }
                if let cached {
                    if !Task.isCancelled { continuation.yield(.value(cached.data, verified: allowNetwork)) }
                } else if allowNetwork, !Task.isCancelled {
                    do {
                        let task = registerImage(key: key, identity: nil, subscriber: subscriber,
                                                 priority: .visible, cachePurpose: .library) { [self] in
                            try await client.folderThumbnail(folderID: folderID, cacheKey: cacheKey,
                                                             sequence: sequence, space: space)
                        }
                        let result = try await task.value
                        if !Task.isCancelled { continuation.yield(.value(result.data, verified: true)) }
                    } catch {
                        if !Task.isCancelled {
                            continuation.yield(.failure(RepositoryError.record(error, operation: "Folder cover")))
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.task?.cancel()
                Task { await self.releaseImage(key: key, subscriber: subscriber) }
            }
        }
    }

    public func setConfiguredThumbnailSize(_ size: ThumbnailSize) async throws {
        try await store.setConfiguredThumbnailSize(size)
    }

    private func bestCachedFallback(_ descriptor: ThumbnailInfo,
                                    target: ThumbnailSize, collection: PhotoCollectionDescriptor) async -> (entry: CacheEntry, size: ThumbnailSize)? {
        for candidate in Self.fallbackSizes(for: target) {
            let identity = CacheKey.thumbnailIdentity(scope: collection.contentScope, namespace: namespace,
                                                      descriptor: descriptor, size: candidate, collection: collection)
            if let entry = try? await store.getThumbnail(identity) { return (entry, candidate) }
        }
        return nil
    }

    /// The size to fetch when `target` is not ready: the next smaller ready size, else the next
    /// larger one. With none ready, `target` itself, which then only reads the cache.
    static func readySubstitute(_ descriptor: ThumbnailInfo, for target: ThumbnailSize) -> ThumbnailSize {
        let order: [ThumbnailSize] = switch target {
        case .sm: [.m, .xl]
        case .m: [.sm, .xl]
        case .xl: [.m, .sm]
        }
        return order.first(where: descriptor.isReady) ?? target
    }

    private static func fallbackSizes(for target: ThumbnailSize) -> [ThumbnailSize] {
        switch target {
        case .sm: [.m, .xl]
        case .m: [.xl, .sm]
        case .xl: [.m, .sm]
        }
    }

    /// Whether the exact thumbnail is cached. A cached viewer preview becomes an ordinary thumbnail.
    func reuseCachedThumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize,
                              collection: PhotoCollectionDescriptor) async -> Bool {
        let source = thumbnailCollection(for: collection)
        let identity = CacheKey.thumbnailIdentity(scope: source.contentScope, namespace: namespace, descriptor: descriptor, size: size, collection: source)
        guard (try? await store.hasThumbnail(identity)) == true else { return false }
        try? await store.promotePreviewThumbnail(identity.key)
        return true
    }

    /// Resolves one thumbnail through the normal shared cache pipeline without retaining bytes,
    /// reporting bytes transferred in a successful image response. Exact cache hits are current
    /// for their cache_key and report zero downloaded bytes. Bulk callers must use `.prefetch`
    /// so visible browsing can move ahead in the gate.
    public func cacheThumbnailMeasurement(_ descriptor: ThumbnailInfo, size: ThumbnailSize,
                                          collection: PhotoCollectionDescriptor,
                                          priority: RequestPriority = .prefetch) async throws -> ThumbnailCacheMeasurement {
        try Task.checkCancellation()
        let source = thumbnailCollection(for: collection)
        guard !source.isSessionDerived else { throw RepositoryError.stale("The source collection is no longer available.") }
        let key = CacheKey.thumbnail(scope: source.contentScope, namespace: namespace, descriptor: descriptor, size: size, collection: source)
        if await reuseCachedThumbnail(descriptor, size: size, collection: source) {
            return ThumbnailCacheMeasurement(outcome: .reused, downloadedBytes: 0)
        }
        try Task.checkCancellation()
        let subscriber = UUID()
        let task = registerImage(descriptor, size: size, key: key, collection: source,
                                 subscriber: subscriber, priority: priority,
                                 cachePurpose: .library)
        return try await withTaskCancellationHandler {
            do {
                let resolution = try await task.value
                try Task.checkCancellation()
                try? await store.promotePreviewThumbnail(key)
                releaseImage(key: key, subscriber: subscriber)
                return ThumbnailCacheMeasurement(outcome: resolution.outcome,
                                                 downloadedBytes: resolution.downloadedBytes)
            } catch {
                releaseImage(key: key, subscriber: subscriber)
                throw error
            }
        } onCancel: {
            Task { await self.releaseImage(key: key, subscriber: subscriber) }
        }
    }

    private func registerImage(_ descriptor: ThumbnailInfo, size: ThumbnailSize, key: String,
                               collection: PhotoCollectionDescriptor,
                               subscriber: UUID, priority: RequestPriority,
                               cachePurpose: ThumbnailCachePurpose) -> Task<ImageResolution, Error> {
        let identity = CacheKey.thumbnailIdentity(scope: collection.contentScope, namespace: namespace, descriptor: descriptor, size: size, collection: collection)
        return registerImage(key: key, identity: identity, subscriber: subscriber, priority: priority, cachePurpose: cachePurpose) { [self] in
            if collection.isSessionDerived {
                throw RepositoryError.unexpected("Collection access is unavailable.")
            }
            if collection.incomingAlbumIdentity != nil {
                guard let reference = await incomingReference(for: collection) else {
                    throw RepositoryError.unavailable("Shared album access is unavailable.")
                }
                return try await client.incomingThumbnail(descriptor, size: size, reference: reference)
            }
            if let albumID = collection.albumID {
                return try await client.albumThumbnail(descriptor, size: size, albumID: albumID)
            }
            guard let space = collection.space else { throw RepositoryError.unexpected("Collection space is unavailable.") }
            return try await client.thumbnail(descriptor, size: size, space: space)
        }
    }

    private func registerImage(key: String, identity: ThumbnailCacheIdentity?, subscriber: UUID, priority: RequestPriority,
                               cachePurpose: ThumbnailCachePurpose,
                               request: @escaping @Sendable () async throws -> Data) -> Task<ImageResolution, Error> {
        if var job = imageWork.thumbnailJobs[key] {
            job.subscribers.insert(subscriber)
            imageWork.thumbnailJobs[key] = job
            if priority == .visible { Task { await gate.promote(job.id) } }
            return job.task
        }
        let id = UUID()
        let task = Task<ImageResolution, Error> {
            defer { finishImageJob(key: key, id: id) }
            let generation = await store.currentGeneration()
            try await gate.acquire(.thumbnail, priority: priority, id: id)
            defer { Task { await gate.release(.thumbnail) } }
            try Task.checkCancellation()
            try await connect()
            let data = try await request()
            try Task.checkCancellation()
            do {
                try await store.put(key, kind: cachePurpose.kind, data: data, validatedRun: runID,
                                    expectedGeneration: generation, thumbnail: identity)
                return ImageResolution(data: data, outcome: .fetched, downloadedBytes: data.count)
            } catch {
                return ImageResolution(data: data, outcome: .cacheWriteFailed, downloadedBytes: data.count)
            }
        }
        imageWork.thumbnailJobs[key] = SharedJob(id: id, task: task, subscribers: [subscriber])
        return task
    }

    private func releaseImage(key: String, subscriber: UUID) {
        guard var job = imageWork.thumbnailJobs[key] else { return }
        job.subscribers.remove(subscriber)
        if job.subscribers.isEmpty && !imageWork.thumbnailFinishWithoutSubscribers.contains(key) {
            job.task.cancel(); imageWork.thumbnailJobs.removeValue(forKey: key); cancelIdleLogin()
        }
        else { imageWork.thumbnailJobs[key] = job }
    }

    private func finishImageJob(key: String, id: UUID) {
        imageWork.thumbnailFinishWithoutSubscribers.remove(key)
        guard let job = imageWork.thumbnailJobs[key], job.id == id,
              job.subscribers.isEmpty else { return }
        imageWork.thumbnailJobs.removeValue(forKey: key)
        cancelIdleLogin()
    }
}

private enum CachedThumbnailLookup {
    case read
    case known(CacheEntry?)
}
