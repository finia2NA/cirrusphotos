import Foundation
import SynologyAPI

extension CachedPhotosRepository {
    /// Returns compressed original-image bytes. Cached bytes arrive first and are then
    /// validated at most once per app run when network access is allowed.
    public func fullImage(_ resource: FullImageResource, allowNetwork: Bool = true,
                          priority: RequestPriority = .visible,
                          progress: (@Sendable (TransferProgress) -> Void)? = nil)
        -> AsyncStream<ResourceEvent<Data>> {
        let subscriber = UUID()
        let producer = StreamProducer()
        let requestedAt = ContinuousClock.now
        return AsyncStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
            producer.task = Task {
                let schedulingDelay = ContinuousClock.now - requestedAt
                let key = CacheKey.fullImage(namespace: namespace, resource: resource)
                if let progress { registerFullImageProgress(progress, key: key, subscriber: subscriber) }
                var cached: CacheEntry?
                let readStart = ContinuousClock.now
                do {
                    cached = try await store.get(key)
                    // An API error body served with status 200 was once cached as the original.
                    if let entry = cached, let code = PhotoDownloadValidation.apiErrorCode(in: entry.data) {
                        SynologyDiagnostics.originals.error(
                            "Original cache entry is an API error body, discarding unit_id=\(resource.unitID, privacy: .public) code=\(code, privacy: .public)"
                        )
                        try await store.remove(key)
                        cached = nil
                    }
                } catch {
                    cached = nil
                    SynologyDiagnostics.originals.error(
                        "Original cache read failed unit_id=\(resource.unitID, privacy: .public) error=\(error.logSummary, privacy: .public)"
                    )
                }
                SynologyDiagnostics.originals.info(
                    "Original cache read unit_id=\(resource.unitID, privacy: .public) scheduling_delay=\(String(describing: schedulingDelay), privacy: .public) read_duration=\(String(describing: ContinuousClock.now - readStart), privacy: .public) cancelled=\(Task.isCancelled, privacy: .public)"
                )
                guard !Task.isCancelled else { continuation.finish(); return }
                if let cached {
                    SynologyDiagnostics.originals.info(
                        "Original cache hit unit_id=\(resource.unitID, privacy: .public) bytes=\(cached.data.count, privacy: .public) validated_this_run=\(cached.validatedRun == self.runID, privacy: .public)"
                    )
                    continuation.yield(.value(cached.data, verified: cached.validatedRun == runID))
                } else {
                    SynologyDiagnostics.originals.info(
                        "Original cache miss unit_id=\(resource.unitID, privacy: .public)"
                    )
                }
                guard allowNetwork && cached?.validatedRun != runID else {
                    if let cached {
                        progress?(TransferProgress(completedBytes: Int64(cached.data.count),
                                                   totalBytes: Int64(cached.data.count)))
                    }
                    SynologyDiagnostics.originals.info(
                        "Original network request skipped unit_id=\(resource.unitID, privacy: .public) network_allowed=\(allowNetwork, privacy: .public) already_validated=\(cached?.validatedRun == self.runID, privacy: .public)"
                    )
                    continuation.finish()
                    return
                }
                do {
                    let task = registerFullImage(resource, key: key, subscriber: subscriber,
                                                 priority: priority)
                    let current = try await task.value
                    guard !Task.isCancelled else { continuation.finish(); return }
                    continuation.yield(.value(current.data, verified: true))
                } catch {
                    if !Task.isCancelled && !(error is CancellationError) &&
                        !(error is NetworkGateError && priority == .prefetch) {
                        SynologyDiagnostics.originals.error(
                            "Original request failed unit_id=\(resource.unitID, privacy: .public) priority=\(String(describing: priority), privacy: .public) error=\(error.logSummary, privacy: .public)"
                        )
                        continuation.yield(.failure(RepositoryError.record(error, operation: "Original image")))
                    } else if error is CancellationError || Task.isCancelled {
                        SynologyDiagnostics.originals.debug(
                            "Original request cancelled unit_id=\(resource.unitID, privacy: .public)"
                        )
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.task?.cancel()
                Task {
                    await self.releaseFullImage(
                        key: CacheKey.fullImage(namespace: self.namespace, resource: resource),
                        subscriber: subscriber
                    )
                }
            }
        }
    }

    /// Byte progress of the shared full-image transfer for `resource`, whoever started it. The
    /// latest known value is delivered first. The stream never finishes on its own.
    public func fullImageProgress(_ resource: FullImageResource) -> AsyncStream<TransferProgress> {
        let key = CacheKey.fullImage(namespace: namespace, resource: resource)
        let subscriber = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: TransferProgress.self,
                                                            bufferingPolicy: .bufferingNewest(1))
        registerFullImageProgress({ continuation.yield($0) }, key: key, subscriber: subscriber)
        continuation.onTermination = { @Sendable _ in
            Task { await self.unregisterFullImageProgress(key: key, subscriber: subscriber) }
        }
        return stream
    }

    private func unregisterFullImageProgress(key: String, subscriber: UUID) {
        imageWork.fullImageProgressObservers[key]?[subscriber] = nil
        if imageWork.fullImageProgressObservers[key]?.isEmpty == true {
            imageWork.fullImageProgressObservers[key] = nil
        }
    }

    public func promoteFullImage(_ resource: FullImageResource) async {
        let key = CacheKey.fullImage(namespace: namespace, resource: resource)
        if let job = imageWork.fullImageJobs[key] { await fullImageGate.promote(job.id) }
    }

    private func registerFullImage(_ resource: FullImageResource, key: String, subscriber: UUID,
                                   priority: RequestPriority) -> Task<FullImageResolution, Error> {
        if var job = imageWork.fullImageJobs[key] {
            SynologyDiagnostics.originals.info(
                "Original job joined unit_id=\(resource.unitID, privacy: .public) subscribers=\(job.subscribers.count + 1, privacy: .public) priority=\(String(describing: priority), privacy: .public)"
            )
            job.subscribers.insert(subscriber)
            imageWork.fullImageJobs[key] = job
            if priority == .visible { Task { await fullImageGate.promote(job.id) } }
            return job.task
        }
        let id = UUID()
        let task = Task<FullImageResolution, Error> {
            defer { finishFullImageJob(key: key, id: id) }
            let generation = await store.currentGeneration()
            let gateStart = ContinuousClock.now
            try await fullImageGate.acquire(priority: priority, id: id)
            SynologyDiagnostics.originals.info(
                "Original gate acquired unit_id=\(resource.unitID, privacy: .public) priority=\(String(describing: priority), privacy: .public) waited=\(String(describing: ContinuousClock.now - gateStart), privacy: .public)"
            )
            do {
                try Task.checkCancellation()
                let connectStart = ContinuousClock.now
                try await connect()
                SynologyDiagnostics.originals.info(
                    "Original connection ready unit_id=\(resource.unitID, privacy: .public) took=\(String(describing: ContinuousClock.now - connectStart), privacy: .public)"
                )
                let prior = try? await store.get(key)
                SynologyDiagnostics.originals.info(
                    "Downloading or validating original unit_id=\(resource.unitID, privacy: .public) priority=\(String(describing: priority), privacy: .public) has_etag=\(prior?.etag != nil, privacy: .public) has_last_modified=\(prior?.lastModified != nil, privacy: .public)"
                )
                var response = try await client.fullImage(
                    resource, etag: prior?.etag, lastModified: prior?.lastModified,
                    progress: { value in
                        Task { await self.publishFullImageProgress(value, key: key, id: id) }
                    }
                )
                if response.notModified && prior == nil {
                    response = try await client.fullImage(
                        resource, etag: nil, lastModified: nil,
                        progress: { value in
                            Task { await self.publishFullImageProgress(value, key: key, id: id) }
                        }
                    )
                }
                try Task.checkCancellation()
                let result: FullImageResolution
                if response.notModified, let prior {
                    SynologyDiagnostics.originals.info(
                        "Original validated without replacement unit_id=\(resource.unitID, privacy: .public) bytes=\(prior.data.count, privacy: .public)"
                    )
                    do {
                        try await store.markValidated(key, run: runID, expectedGeneration: generation)
                    } catch {
                        SynologyDiagnostics.originals.error(
                            "Original validation could not be persisted unit_id=\(resource.unitID, privacy: .public) error=\(error.logSummary, privacy: .public)"
                        )
                    }
                    result = FullImageResolution(data: prior.data)
                } else {
                    guard let data = response.data else { throw SynologyAPIError.invalidResponse }
                    SynologyDiagnostics.originals.info(
                        "Original downloaded unit_id=\(resource.unitID, privacy: .public) bytes=\(data.count, privacy: .public)"
                    )
                    do {
                        try await store.put(key, kind: .fullImage, data: data, validatedRun: runID,
                                            etag: response.etag, lastModified: response.lastModified,
                                            expectedGeneration: generation)
                    } catch {
                        SynologyDiagnostics.originals.error(
                            "Original download could not be cached unit_id=\(resource.unitID, privacy: .public) bytes=\(data.count, privacy: .public) error=\(error.logSummary, privacy: .public)"
                        )
                    }
                    result = FullImageResolution(data: data)
                }
                await fullImageGate.release(id)
                return result
            } catch {
                SynologyDiagnostics.originals.info(
                    "Original job ended with error unit_id=\(resource.unitID, privacy: .public) cancelled=\(Task.isCancelled, privacy: .public) error=\(error.logSummary, privacy: .public)"
                )
                await fullImageGate.release(id)
                throw error
            }
        }
        imageWork.fullImageJobs[key] = SharedJob(id: id, task: task, subscribers: [subscriber])
        imageWork.fullImageProgress[key] = FullImageProgressState(jobID: id)
        return task
    }

    private func releaseFullImage(key: String, subscriber: UUID) {
        unregisterFullImageProgress(key: key, subscriber: subscriber)
        guard var job = imageWork.fullImageJobs[key] else { return }
        job.subscribers.remove(subscriber)
        if job.subscribers.isEmpty && !imageWork.fullImageFinishWithoutSubscribers.contains(key) {
            SynologyDiagnostics.originals.info("Original job cancelled, last subscriber left")
            job.task.cancel()
            imageWork.fullImageJobs.removeValue(forKey: key)
            if imageWork.fullImageProgress[key]?.jobID == job.id { imageWork.fullImageProgress[key] = nil }
            Task { await fullImageGate.release(job.id) }
            cancelIdleLogin()
        } else {
            imageWork.fullImageJobs[key] = job
        }
    }

    private func finishFullImageJob(key: String, id: UUID) {
        if imageWork.fullImageProgress[key]?.jobID == id { imageWork.fullImageProgress[key] = nil }
        imageWork.fullImageFinishWithoutSubscribers.remove(key)
        guard let job = imageWork.fullImageJobs[key], job.id == id,
              job.subscribers.isEmpty else { return }
        imageWork.fullImageJobs.removeValue(forKey: key)
        cancelIdleLogin()
    }

    private func registerFullImageProgress(
        _ observer: @escaping @Sendable (TransferProgress) -> Void,
        key: String, subscriber: UUID
    ) {
        imageWork.fullImageProgressObservers[key, default: [:]][subscriber] = observer
        if let current = imageWork.fullImageProgress[key]?.latest { observer(current) }
    }

    private func publishFullImageProgress(_ progress: TransferProgress, key: String, id: UUID) {
        // Updates arrive through unordered tasks: drop those of a finished job and those behind the latest.
        guard var state = imageWork.fullImageProgress[key], state.jobID == id else { return }
        if let latest = state.latest, latest.completedBytes > progress.completedBytes { return }
        state.latest = progress
        imageWork.fullImageProgress[key] = state
        for observer in imageWork.fullImageProgressObservers[key]?.values ?? [:].values {
            observer(progress)
        }
    }
}
