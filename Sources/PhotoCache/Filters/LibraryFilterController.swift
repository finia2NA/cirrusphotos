import Foundation
import SynologyAPI

public struct LibraryFilterCatalog: Codable, Equatable, Sendable {
    public var cameras: [String] = []
    public var lenses: [String] = []
    public var extensions: [String] = []
    public var tags: [String] = []
    public init() {}
}

public enum LibraryFilterSectionState: String, Sendable { case unseen, provisional, verified, failed }
public enum LibraryFilterScanDirection: Equatable, Sendable { case newer, older }

public struct TimelineSectionLoadProgress: Equatable, Sendable {
    public enum State: Equatable, Sendable { case idle, running, canceling, finished }
    public var total: Int
    public var processed: Int
    public var indexed: Int
    public var verified: Int
    public var provisional: Int
    public var failed: Int
    public var remaining: Int
    public var isDiscoveringCachedPages: Bool
    public var hasInitialUnverifiedSection: Bool
    public var currentSectionLabel: String?
    public var matchCount: Int?
    public var state: State
    public var failures: [String]

    public init(total: Int, processed: Int, indexed: Int = 0, verified: Int, provisional: Int,
                failed: Int, remaining: Int, isDiscoveringCachedPages: Bool = false,
                hasInitialUnverifiedSection: Bool = false, currentSectionLabel: String?,
                matchCount: Int?, state: State, failures: [String]) {
        self.total = total; self.processed = processed; self.indexed = indexed
        self.verified = verified; self.provisional = provisional; self.failed = failed
        self.remaining = remaining; self.isDiscoveringCachedPages = isDiscoveringCachedPages
        self.hasInitialUnverifiedSection = hasInitialUnverifiedSection
        self.currentSectionLabel = currentSectionLabel; self.matchCount = matchCount
        self.state = state; self.failures = failures
    }
}

public struct LibraryFilterReference: Hashable, Sendable {
    public let sourceSectionIndex: Int
    public let sourcePageOffset: Int
    public let itemID: Int64
    public var sourceVerified: Bool = true
}

public struct LibraryFilterRegistration: Sendable {
    public let descriptor: PhotoCollectionDescriptor
    public let snapshot: TimelineSnapshot
    public let referencesBySection: [[LibraryFilterReference]]
    public let filter: LibraryFilter
    public let revision: UInt64
    public let sourceFingerprint: String
    public let sourceCollection: PhotoCollectionDescriptor
    /// The hidden members of each stack, by the item ID shown for it.
    public var stackMembers: [Int64: [LibraryFilterReference]] = [:]
    /// What each stack shows and offers without reading its hidden files, by shown item ID.
    public var stackSummaries: [Int64: PhotoStackSummary] = [:]
}

/// A stack's favorite count and filenames, known from indexed values alone.
public struct PhotoStackSummary: Equatable, Sendable {
    /// Hidden files that are favorites; the shown file's state is on its item.
    public var favoriteMembers: Int
    /// The name of every file, the shown one first, then in the order of `stackMembers`.
    public var filenames: [String]
    /// Lowercased extensions in the order of `filenames`; empty for a file without one.
    public var fileExtensions: [String] {
        filenames.map { LibraryFilterParsing.fileExtension($0)?.lowercased() ?? "" }
    }

    public init(favoriteMembers: Int, filenames: [String]) {
        self.favoriteMembers = favoriteMembers
        self.filenames = filenames
    }
}

public struct LibraryFilterControllerEvent: Sendable {
    public let catalog: LibraryFilterCatalog
    public let progress: TimelineSectionLoadProgress
    public let registration: LibraryFilterRegistration?
}

private struct LibraryFilterRecord: Equatable, Sendable {
    let reference: LibraryFilterReference
    let time: Int64
    let values: LibraryFilterValues
}

public actor LibraryFilterController {
    private struct ReadResult: Sendable {
        let index: Int
        let emissions: [(items: [PhotoItem?], verified: Bool)]
        let failure: String?
    }

    private static let cacheReadBatchSize = 64
    private static let scanGroupSize = 64
    private static let demandLimit = 8
    /// A full sync replaces thousands of pages; rebuilding the option lists for each took seconds.
    private static let catalogPublishInterval = Duration.seconds(1)
    private let repository: CachedPhotosRepository
    private let sourceFingerprint: String
    private let sourceCollection: PhotoCollectionDescriptor
    private let sourceSnapshot: TimelineSnapshot
    private let sectionIndexByAddress: [DayPageAddress: Int]
    private var recordsBySection: [Int: [LibraryFilterRecord]] = [:]
    private var cachedCatalog: LibraryFilterCatalog?
    /// The last catalog built and when, so published events rebuild it at most once per interval.
    private var builtCatalog: (catalog: LibraryFilterCatalog, at: ContinuousClock.Instant)?
    private var catalogRefreshTask: Task<Void, Never>?
    private var publishedStaleCatalog = false
    private var lookupKeys: [String: String] = [:]
    private var persistedCatalog = LibraryFilterCatalog()
    private var catalogAdmission: MetadataStoreAdmission?
    private var catalogWriteTask: Task<Void, Never>?
    private var cachedRegistration: LibraryFilterRegistration?
    private var states: [LibraryFilterSectionState]
    private var activeFilter: LibraryFilter?
    private var descriptor: PhotoCollectionDescriptor?
    private var revision: UInt64 = 0
    private var observers: [UUID: AsyncStream<LibraryFilterControllerEvent>.Continuation] = [:]
    private var cacheDiscoveryTask: Task<Void, Never>?
    private var cacheDiscoveryComplete = false
    private var pageObservation: CollectionPageObservation?
    private var pageObservationTask: Task<Void, Never>?
    private var invalidationTask: Task<Void, Never>?
    private var itemChangeTask: Task<Void, Never>?
    private var stopped = false
    private var scheduler: Task<Void, Never>?
    private var pending: [Int] = []
    private var activeIndices = Set<Int>()
    private var lastDemand: (direction: LibraryFilterScanDirection, sources: [Int], generation: UInt64)?
    private var failureMessages: [Int: String] = [:]
    /// Sections whose read failed while reads were not allowed. Each is read once more when they
    /// are allowed again, so a read that keeps withdrawing the verification cannot repeat forever.
    private var interruptedIndices = Set<Int>()
    private var networkAllowed: Bool
    private var scanDirty = false

    public init(repository: CachedPhotosRepository, snapshot: TimelineSnapshot, sourceCollection: PhotoCollectionDescriptor,
                networkAllowed: Bool = true) {
        self.repository = repository
        self.networkAllowed = networkAllowed
        self.sourceCollection = sourceCollection
        sourceSnapshot = snapshot
        sectionIndexByAddress = Dictionary(snapshot.sections.enumerated().compactMap { index, section in
            (try? DayPageAddress(section: section, collection: sourceCollection)).map { ($0, index) }
        }, uniquingKeysWith: { first, _ in first })
        sourceFingerprint = snapshot.fingerprint
        states = Array(repeating: .unseen, count: snapshot.sections.count)
    }

    deinit {
        cacheDiscoveryTask?.cancel(); scheduler?.cancel(); pageObservationTask?.cancel(); invalidationTask?.cancel(); catalogWriteTask?.cancel()
        itemChangeTask?.cancel(); catalogRefreshTask?.cancel()
    }

    public func observe() -> AsyncStream<LibraryFilterControllerEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            observers[id] = continuation
            continuation.yield(makeEvent())
            continuation.onTermination = { @Sendable _ in Task { await self.removeObserver(id) } }
        }
    }

    public func indexCachedPages(reconcile: Bool = false) async {
        guard !stopped else { return }
        startCacheDiscovery(reconcile: reconcile)
        await cacheDiscoveryTask?.value
    }

    private func startCacheDiscovery(reconcile: Bool = false) {
        guard !stopped, !(cacheDiscoveryComplete && !reconcile) else { return }
        if cacheDiscoveryTask == nil {
            cacheDiscoveryComplete = false
            cacheDiscoveryTask = Task {
                await self.loadCachedCatalog()
                await self.observePagesIfNeeded()
                await self.discoverCachedPages()
            }
            publish()
        }
    }

    func ingest(sectionIndex: Int, items: [PhotoItem], verified: Bool) {
        guard !stopped, states.indices.contains(sectionIndex) else { return }
        if replace(sectionIndex: sectionIndex, items: items.map(Optional.some), verified: verified) { publish() }
    }

    public func apply(_ filter: LibraryFilter) -> LibraryFilterRegistration {
        startCacheDiscovery()
        pending.removeAll()
        lastDemand = nil
        activeFilter = filter
        descriptor = .libraryFilter(UUID(), scope: sourceCollection.contentScope)
        revision &+= 1
        cachedRegistration = nil
        let registration = makeRegistration()!
        publish(registration)
        readUncachedSectionsForStacking()
        return registration
    }

    public func currentEvent() -> LibraryFilterControllerEvent { makeEvent() }

    public func demandVisibleResultSections(_ syntheticSectionIndices: [Int],
                                            direction: LibraryFilterScanDirection,
                                            userScrollGeneration: UInt64) {
        guard let registration = makeRegistration() else { return }
        let sourceIndices = Array(Set(syntheticSectionIndices.flatMap { synthetic -> [Int] in
            guard registration.referencesBySection.indices.contains(synthetic) else { return [] }
            // A stack's members can sit on other days; actions on it need them verified too.
            return registration.referencesBySection[synthetic].flatMap { reference in
                [reference.sourceSectionIndex] + (registration.stackMembers[reference.itemID] ?? []).map(\.sourceSectionIndex)
            }
        })).sorted()
        guard let first = sourceIndices.first, let last = sourceIndices.last else { return }
        if let lastDemand, lastDemand.direction == direction,
           lastDemand.sources == sourceIndices, lastDemand.generation == userScrollGeneration { return }
        lastDemand = (direction, sourceIndices, userScrollGeneration)

        // The sections past the visible ones are visited only until the limit is reached.
        let beyond = switch direction {
        case .newer: stride(from: first - 1, through: 0, by: -1)
        case .older: stride(from: last + 1, through: states.count - 1, by: 1)
        }
        enqueue(sourceIndices + beyond.lazy.filter(canRead).prefix(Self.demandLimit), limit: Self.demandLimit, front: true)
    }

    public func loadInitialBatch() {
        enqueue(states.indices, limit: Self.demandLimit)
    }

    public func setNetworkAllowed(_ allowed: Bool) {
        guard allowed != networkAllowed else { return }
        networkAllowed = allowed
        guard allowed, !stopped else { return }
        // The source timeline is now verified this run, so Diff-proven cached pages
        // can be reread as verified without a request.
        if cacheDiscoveryTask == nil { startCacheDiscovery(reconcile: true) }
        if !pending.isEmpty { startSchedulerIfNeeded() }
    }

    public func retryFailed() {
        let failed = states.indices.filter { states[$0] == .failed }
        guard !stopped, !failed.isEmpty else { return }
        failureMessages.removeAll()
        for index in failed { states[index] = recordsBySection[index] == nil ? .unseen : .provisional }
        enqueue(failed, limit: nil, front: true)
        publish()
    }

    public func unregisterFilter() {
        pending.removeAll()
        activeFilter = nil
        descriptor = nil
        cachedRegistration = nil
        lastDemand = nil
        revision &+= 1
        publish(nil)
    }

    public func shutdown() async {
        let finalCatalog = cacheDiscoveryComplete ? makeCatalog() : nil
        let admission = catalogAdmission
        stopped = true
        cacheDiscoveryTask?.cancel()
        pageObservationTask?.cancel()
        invalidationTask?.cancel()
        itemChangeTask?.cancel()
        catalogWriteTask?.cancel()
        catalogRefreshTask?.cancel()
        if let pageObservation { await repository.removeCollectionPageObserver(pageObservation.id) }
        pageObservation = nil
        scheduler?.cancel()
        pending.removeAll()
        activeIndices.removeAll()
        observers.values.forEach { $0.finish() }
        observers.removeAll()
        if let finalCatalog, let admission {
            try? await repository.storeFilterOptionCatalog(finalCatalog, for: sourceCollection, originalAdmission: admission)
        }
    }

    private func discoverCachedPages() async {
        if sourceCollection.isSessionDerived { await discoverCachedPagesByReading() }
        else if let pages = try? await repository.cachedFilterPages(collection: sourceCollection, days: nil) {
            guard !stopped, !Task.isCancelled else { return }
            if applyCachedFilterPages(pages) { publish() }
        }
        guard !stopped, !Task.isCancelled else { return }
        cacheDiscoveryComplete = true
        cachedCatalog = nil
        persistedCatalog = makeCatalog()
        await persistCatalog()
        guard !stopped, !Task.isCancelled else { return }
        cacheDiscoveryTask = nil
        publish()
        readUncachedSectionsForStacking()
    }

    /// Stacks are built from loaded sections only, so stacking reads the days that have no
    /// cached page. Cached days are verified as they are shown, like any filter.
    private func readUncachedSectionsForStacking() {
        guard activeFilter?.stacking != nil, cacheDiscoveryComplete else { return }
        enqueue(states.indices.filter { states[$0] == .unseen }, limit: nil)
    }

    private func discoverCachedPagesByReading() async {
        for start in stride(from: 0, to: states.count, by: Self.cacheReadBatchSize) {
            guard !stopped, !Task.isCancelled else { break }
            let indices = Array(start..<min(start + Self.cacheReadBatchSize, states.count))
            let results = await read(indices, allowNetwork: false)
            guard !stopped, !Task.isCancelled else { break }
            var changed = false
            for result in results {
                for emission in result.emissions {
                    changed = replace(sectionIndex: result.index, items: emission.items,
                                      verified: emission.verified) || changed
                }
            }
            if changed { publish() }
        }
    }

    private func applyCachedFilterPages(_ pages: [MetadataFilterPage], only indices: Set<Int>? = nil) -> Bool {
        var changed = false
        for page in pages {
            guard let index = sectionIndexByAddress[page.address], indices?.contains(index) ?? true else { continue }
            let records = page.entries.compactMap { entry -> LibraryFilterRecord? in
                guard let time = entry.time else { return nil }
                return LibraryFilterRecord(reference: .init(sourceSectionIndex: index, sourcePageOffset: entry.ordinal,
                                                            itemID: entry.itemID, sourceVerified: page.verified),
                                           time: time, values: entry.values)
            }
            changed = replace(sectionIndex: index, records: records, verified: page.verified) || changed
        }
        return changed
    }

    private func observePagesIfNeeded() async {
        guard pageObservation == nil, !stopped else { return }
        let observation = await repository.observeCollectionPages(collection: sourceCollection, sections: Set(sourceSnapshot.sections))
        guard !stopped, !Task.isCancelled else {
            await repository.removeCollectionPageObserver(observation.id)
            return
        }
        pageObservation = observation
        let invalidations = await repository.observeMetadataChanges(collection: sourceCollection)
        guard !stopped, !Task.isCancelled else { return }
        invalidationTask = Task { [weak self, repository] in
            for await _ in invalidations.changes {
                guard !Task.isCancelled else { break }
                if let change = await repository.takeMetadataChanges(invalidations.id) {
                    await self?.invalidateSource(change)
                }
            }
        }
        let itemChanges = await repository.photoItemChanges()
        guard !stopped, !Task.isCancelled else { return }
        let scope = sourceCollection.contentScope
        itemChangeTask = Task { [weak self] in
            for await change in itemChanges where change.scope == scope && !change.favoriteValues.isEmpty {
                guard !Task.isCancelled else { break }
                await self?.applyFavorites(change.favoriteValues)
            }
        }
        pageObservationTask = Task { [weak self, repository] in
            for await _ in observation.changes {
                guard !Task.isCancelled else { break }
                let sections = await repository.takeCollectionPageChanges(observation.id)
                await self?.receiveCachedPages(sections)
            }
        }
    }

    /// Favorite writes, expected or settled, update the records so stacks count favorited files
    /// without waiting for the pages to be read again.
    private func applyFavorites(_ favorites: [Int64: Bool]) {
        var changed = false
        for (index, records) in recordsBySection
        where records.contains(where: { favorites[$0.reference.itemID].map { [isFavorite = $0.values.isFavorite] in $0 != isFavorite } ?? false }) {
            recordsBySection[index] = records.map { record in
                guard let favorite = favorites[record.reference.itemID], favorite != record.values.isFavorite else { return record }
                var values = record.values
                values.isFavorite = favorite
                return LibraryFilterRecord(reference: record.reference, time: record.time, values: values)
            }
            changed = true
        }
        guard changed, activeFilter?.stacking != nil else { return }
        cachedRegistration = nil
        publish()
    }

    private func invalidateSource(_ change: MetadataCollectionInvalidation) {
        var invalidated: [Int] = []
        for index in states.indices {
            guard let raw = sourceSnapshot.sections[index].list.first,
                  let day = try? CaptureDay(year: raw.year, month: raw.month, day: raw.day),
                  change.days == nil || change.days!.contains(day),
                  states[index] == .verified else { continue }
            states[index] = .provisional
            recordsBySection[index] = recordsBySection[index]?.map { record in
                var reference = record.reference
                reference.sourceVerified = false
                return LibraryFilterRecord(reference: reference, time: record.time, values: record.values)
            }
            invalidated.append(index)
        }
        guard !invalidated.isEmpty else { return }
        revision &+= 1
        cachedRegistration = nil
        publish()
        if activeFilter != nil { enqueue(invalidated, limit: Self.demandLimit) }
    }

    private func receiveCachedPages(_ sections: Set<TimelineSection>) async {
        let indices = sourceSnapshot.sections.indices.filter { sections.contains(sourceSnapshot.sections[$0]) }
        if !sourceCollection.isSessionDerived {
            let days = Set(indices.compactMap { index in
                sourceSnapshot.sections[index].list.first.flatMap { try? CaptureDay(year: $0.year, month: $0.month, day: $0.day) }
            })
            guard !days.isEmpty, let pages = try? await repository.cachedFilterPages(collection: sourceCollection, days: days) else { return }
            guard !stopped, !Task.isCancelled else { return }
            if applyCachedFilterPages(pages, only: Set(indices)) { publish() }
            return
        }
        for start in stride(from: 0, to: indices.count, by: Self.cacheReadBatchSize) {
            guard !stopped, !Task.isCancelled else { return }
            let batch = Array(indices[start..<min(start + Self.cacheReadBatchSize, indices.count)])
            let results = await read(batch, allowNetwork: false)
            guard !stopped, !Task.isCancelled else { return }
            var changed = false
            for result in results {
                for emission in result.emissions {
                    changed = replace(sectionIndex: result.index, items: emission.items,
                                      verified: emission.verified) || changed
                }
            }
            if changed { publish() }
        }
    }

    /// Whether a section still needs a read that nothing has started. A failed one waits for a retry.
    private func canRead(_ index: Int) -> Bool {
        (states[index] == .unseen || states[index] == .provisional) && !activeIndices.contains(index)
    }

    /// Queues up to `limit` sections. With `front` they come before everything queued, and those
    /// already waiting move there, which costs one pass over the queue.
    private func enqueue(_ indices: some Sequence<Int>, limit: Int?, front: Bool = false) {
        guard !stopped else { return }
        let queued = front ? [] : Set(pending)
        var added: [Int] = []
        for index in indices where canRead(index) && !queued.contains(index) {
            if let limit, added.count >= limit { break }
            added.append(index)
        }
        if front {
            let moved = Set(added)
            pending.removeAll(where: moved.contains)
            pending.insert(contentsOf: added, at: 0)
        } else {
            pending.append(contentsOf: added)
        }
        if !pending.isEmpty { startSchedulerIfNeeded() } else { publish() }
    }

    private func startSchedulerIfNeeded() {
        guard networkAllowed, scheduler == nil, !pending.isEmpty else { return }
        scheduler = Task { await scan() }
        publish()
    }

    /// Reads the queue in groups while reads are allowed. What is left waits for `setNetworkAllowed`.
    private func scan() async {
        while !Task.isCancelled, networkAllowed, !pending.isEmpty {
            let group = Array(pending.prefix(Self.scanGroupSize))
            pending.removeFirst(group.count)
            activeIndices.formUnion(group)
            let results = await read(group, allowNetwork: true)
            guard !Task.isCancelled else { break }
            var groupChanged = scanDirty
            var interrupted: [Int] = []
            for result in results {
                activeIndices.remove(result.index)
                var changed = false
                for emission in result.emissions {
                    changed = replace(sectionIndex: result.index, items: emission.items,
                                      verified: emission.verified) || changed
                }
                if result.emissions.last?.verified == true {
                    interruptedIndices.remove(result.index)
                } else if !networkAllowed, interruptedIndices.insert(result.index).inserted {
                    interrupted.append(result.index)
                } else {
                    interruptedIndices.remove(result.index)
                    states[result.index] = .failed
                    failureMessages[result.index] = result.failure ?? "Page validation did not complete."
                    revision &+= 1
                    changed = true
                }
                groupChanged = groupChanged || changed
            }
            pending.insert(contentsOf: interrupted, at: 0)
            scanDirty = false
            if groupChanged { publish() }
        }
        activeIndices.removeAll()
        scheduler = nil
        publish()
    }

    private func read(_ indices: [Int], allowNetwork: Bool) async -> [ReadResult] {
        let batch = allowNetwork
            ? await repository.beginMetadataPageDemandBatch(indices.map { sourceSnapshot.sections[$0] }, collection: sourceCollection)
            : nil
        let results = await withTaskGroup(of: ReadResult.self, returning: [ReadResult].self) { tasks in
            for index in indices {
                let section = sourceSnapshot.sections[index]
                tasks.addTask { [repository] in
                    var emissions: [(items: [PhotoItem?], verified: Bool)] = []
                    var failure: String?
                    for await event in await repository.page(section, collection: self.sourceCollection,
                                                              allowNetwork: allowNetwork,
                                                              priority: .prefetch, pendingRemovals: false) {
                        if Task.isCancelled { break }
                        switch event {
                        case .value(let items, let verified):
                            let slots = items.slots.map(\.item)
                            emissions.append((slots, verified))
                            if allowNetwork { await self.receiveScanEmission(index: index, items: slots, verified: verified) }
                        case .failure(let message): failure = message.localizedDescription
                        }
                    }
                    return .init(index: index, emissions: emissions, failure: failure)
                }
            }
            var result: [ReadResult] = []
            for await value in tasks { result.append(value) }
            return result.sorted { $0.index < $1.index }
        }
        if let batch { await repository.endMetadataPageDemandBatch(batch) }
        return results
    }

    private func receiveScanEmission(index: Int, items: [PhotoItem?], verified: Bool) {
        guard !stopped, !Task.isCancelled else { return }
        if replace(sectionIndex: index, items: items, verified: verified) { scanDirty = true }
    }

    @discardableResult
    private func replace(sectionIndex: Int, items: [PhotoItem?], verified: Bool) -> Bool {
        if !verified && states[sectionIndex] == .verified { return false }
        let records = items.enumerated().compactMap { offset, optional -> LibraryFilterRecord? in
            guard let item = optional else { return nil }
            guard let time = sourceCollection.membershipTime(for: item) else { return nil }
            return LibraryFilterRecord(reference: .init(sourceSectionIndex: sectionIndex, sourcePageOffset: offset, itemID: item.id, sourceVerified: verified),
                                       time: time, values: LibraryFilterValues(item))
        }
        return replace(sectionIndex: sectionIndex, records: records, verified: verified)
    }

    @discardableResult
    private func replace(sectionIndex: Int, records: [LibraryFilterRecord], verified: Bool) -> Bool {
        if !verified && states[sectionIndex] == .verified { return false }
        let nextState: LibraryFilterSectionState = verified ? .verified : .provisional
        guard recordsBySection[sectionIndex] != records || states[sectionIndex] != nextState else { return false }
        recordsBySection[sectionIndex] = records
        cachedCatalog = nil
        cachedRegistration = nil
        states[sectionIndex] = nextState
        if verified { failureMessages.removeValue(forKey: sectionIndex) }
        revision &+= 1
        if cacheDiscoveryComplete { scheduleCatalogWrite() }
        return true
    }

    private func orderedRecords() -> [LibraryFilterRecord] {
        var seen = Set<Int64>()
        return states.indices.flatMap { recordsBySection[$0] ?? [] }.filter {
            seen.insert($0.reference.itemID).inserted
        }
    }

    private func makeRegistration() -> LibraryFilterRegistration? {
        guard let filter = activeFilter, let descriptor else { return nil }
        if let cachedRegistration { return cachedRegistration }
        // Without criteria (stacking alone) every record matches.
        var matching = orderedRecords()
        if !filter.isEmpty {
            let matcher = LibraryFilterMatcher(filter)
            matching = matching.filter { matcher.matches($0.values) }
        }
        var stackMembers: [Int64: [LibraryFilterReference]] = [:]
        var stackSummaries: [Int64: PhotoStackSummary] = [:]
        if let rule = filter.stacking {
            // The filter runs first: only matching items take part in stacks.
            let stacks = PhotoStackGrouper.stacks(matching.map(\.values), itemIDs: matching.map(\.reference.itemID), rule: rule)
            var hidden = Set<Int>()
            for stack in stacks {
                let shownID = matching[stack[0]].reference.itemID
                stackMembers[shownID] = stack.dropFirst().map { matching[$0].reference }
                stackSummaries[shownID] = PhotoStackSummary(
                    favoriteMembers: stack.dropFirst().count { matching[$0].values.isFavorite },
                    filenames: stack.map { matching[$0].values.filename ?? "" })
                hidden.formUnion(stack.dropFirst())
            }
            matching = matching.indices.filter { !hidden.contains($0) }.map { matching[$0] }
        }
        let entries = matching.map { DayTimelineEntry(id: $0.reference.itemID, time: $0.time) }
        let referencesByID = Dictionary(uniqueKeysWithValues: matching.map {
            ($0.reference.itemID, $0.reference)
        })
        let built = DayGroupedTimelineBuilder.build(entries: entries)
        let refs = built.itemIDsBySection.map { $0.compactMap { referencesByID[$0] } }
        var registration = LibraryFilterRegistration(descriptor: descriptor, snapshot: built.snapshot,
                                         referencesBySection: refs, filter: filter, revision: revision, sourceFingerprint: sourceFingerprint, sourceCollection: sourceCollection)
        registration.stackMembers = stackMembers
        registration.stackSummaries = stackSummaries
        cachedRegistration = registration
        return registration
    }

    private func makeCatalog() -> LibraryFilterCatalog {
        if let cachedCatalog { return cachedCatalog }
        let complete = cacheDiscoveryComplete && states.indices.allSatisfy { index in
            states[index] != .unseen && recordsBySection[index]?.count == sourceSnapshot.sections[index].limit
        }
        var cameraByKey: [String: String] = [:], lensByKey: [String: String] = [:]
        var extensions = Set<String>()
        var tagByKey: [String: String] = [:]
        if !complete {
            for value in persistedCatalog.tags { tagByKey[lookupKey(value)] = value }
            for value in persistedCatalog.cameras { cameraByKey[lookupKey(value)] = value }
            for value in persistedCatalog.lenses { lensByKey[lookupKey(value)] = value }
            extensions.formUnion(persistedCatalog.extensions)
        }
        for record in orderedRecords() {
            let values = record.values
            if let camera = values.camera {
                cameraByKey[lookupKey(camera), default: camera] = camera
            }
            if let lens = values.lens {
                lensByKey[lookupKey(lens), default: lens] = lens
            }
            if let ext = values.fileExtension { extensions.insert(ext) }
            for tag in values.tags { tagByKey[lookupKey(tag), default: tag] = tag }
        }
        var result = LibraryFilterCatalog()
        result.cameras = cameraByKey.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        result.lenses = lensByKey.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        result.extensions = extensions.sorted()
        result.tags = tagByKey.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        cachedCatalog = result
        builtCatalog = (result, .now)
        return result
    }

    /// Library values repeat across thousands of items; folding each costs more than a lookup.
    private func lookupKey(_ value: String) -> String {
        if let key = lookupKeys[value] { return key }
        let key = LibraryFilterParsing.lookupKey(value)
        lookupKeys[value] = key
        return key
    }

    /// The catalog for a published event: the last one built while it is younger than the
    /// interval, with a refresh scheduled for when the interval ends.
    private func publishedCatalog() -> LibraryFilterCatalog {
        if let cachedCatalog { return cachedCatalog }
        guard let built = builtCatalog else { return makeCatalog() }
        let age = ContinuousClock.now - built.at
        guard age < Self.catalogPublishInterval else { return makeCatalog() }
        publishedStaleCatalog = true
        if catalogRefreshTask == nil {
            let delay = Self.catalogPublishInterval - age
            catalogRefreshTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                await self?.refreshPublishedCatalog()
            }
        }
        return built.catalog
    }

    private func refreshPublishedCatalog() {
        catalogRefreshTask = nil
        guard !stopped, publishedStaleCatalog else { return }
        publish()
    }

    private func loadCachedCatalog() async {
        do {
            let (catalog, admission) = try await repository.loadFilterOptionCatalog(for: sourceCollection)
            guard !stopped, !Task.isCancelled else { return }
            catalogAdmission = admission
            if let catalog {
                persistedCatalog = catalog
                cachedCatalog = nil
                // Stored options arrive once; they are shown at once instead of after the interval.
                _ = makeCatalog()
                publish()
            }
        } catch { /* Discovery remains usable if this optional cache cannot be read. */ }
    }

    private func scheduleCatalogWrite() {
        catalogWriteTask?.cancel()
        catalogWriteTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.persistCatalog()
        }
    }

    private func persistCatalog() async {
        guard !stopped, !Task.isCancelled, let admission = catalogAdmission else { return }
        let catalog = makeCatalog()
        do {
            try await repository.storeFilterOptionCatalog(catalog, for: sourceCollection, originalAdmission: admission)
            guard !stopped, !Task.isCancelled else { return }
            persistedCatalog = catalog
        } catch { /* A reset or unavailable cache must not block filtering. */ }
    }

    private func makeProgress(registration: LibraryFilterRegistration?) -> TimelineSectionLoadProgress {
        let verified = states.filter { $0 == .verified }.count
        let provisional = states.filter { $0 == .provisional }.count
        let failed = states.filter { $0 == .failed }.count
        let processed = verified + provisional + failed
        let discovering = cacheDiscoveryTask != nil && !cacheDiscoveryComplete
        return .init(total: states.count, processed: processed, indexed: recordsBySection.count,
                     verified: verified, provisional: provisional, failed: failed,
                     remaining: states.filter { $0 != .verified }.count,
                     isDiscoveringCachedPages: discovering,
                     hasInitialUnverifiedSection: states.contains { $0 == .unseen || $0 == .provisional },
                     currentSectionLabel: scheduler == nil ? nil : "Loading collection sections",
                     matchCount: registration?.referencesBySection.reduce(0) { $0 + $1.count },
                     state: scheduler == nil ? (verified == states.count ? .finished : .idle) : .running,
                     failures: failureMessages.sorted { $0.key < $1.key }.map {
                         "Section \($0.key + 1): \($0.value)"
                     })
    }

    private func makeEvent() -> LibraryFilterControllerEvent {
        let registration = makeRegistration()
        return .init(catalog: makeCatalog(), progress: makeProgress(registration: registration), registration: registration)
    }

    private func publish(_ registration: LibraryFilterRegistration? = nil) {
        publishedStaleCatalog = false
        let registration = registration ?? makeRegistration()
        let event = LibraryFilterControllerEvent(catalog: publishedCatalog(), progress: makeProgress(registration: registration),
                                                 registration: registration)
        for observer in observers.values { observer.yield(event) }
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
}
