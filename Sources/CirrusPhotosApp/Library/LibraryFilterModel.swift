import Foundation
import PhotoCache
import SynologyAPI

@MainActor
final class LibraryFilterModel: ObservableObject {
    enum SizeUnit: String, CaseIterable, Identifiable { case KB, MB, GB; var id: String { rawValue } }

    /// The rating criterion offered in the filter: any, unrated, or at least N stars.
    enum RatingChoice: Int, CaseIterable, Identifiable {
        case any = -1, unrated = 0, one, two, three, four, five
        var id: Int { rawValue }

        var title: String {
            switch self {
            case .any: "Any"
            case .unrated: "Unrated"
            case .one, .two, .three, .four, .five:
                String(repeating: "★", count: rawValue) + (self == .five ? "" : " or more")
            }
        }

        var range: OptionalNumericRange<Int> {
            switch self {
            case .any: .init()
            case .unrated: .init(minimum: 0, maximum: 0)
            default: .init(minimum: rawValue, maximum: nil)
            }
        }
    }

    @Published var isPresented = false
    /// Where the filter opens: at its toolbar button, or in the window while the button is in the
    /// toolbar's overflow menu.
    @Published private(set) var opensAtToolbarButton = true
    @Published var draft = LibraryFilter()
    @Published private(set) var committed = LibraryFilter()
    @Published private(set) var catalog = LibraryFilterCatalog()
    @Published private(set) var progress = TimelineSectionLoadProgress(
        total: 0, processed: 0, verified: 0, provisional: 0, failed: 0, remaining: 0,
        currentSectionLabel: nil, matchCount: nil, state: .idle, failures: [])
    @Published private(set) var activeCollection: PhotoCollectionDescriptor?
    @Published private(set) var validationErrors: [String: String] = [:]
    @Published var filenameText = ""; @Published var filenameUsesRegularExpression = false
    @Published var megapixelsMin = ""; @Published var megapixelsMax = ""
    @Published var sizeMin = ""; @Published var sizeMax = ""
    @Published var sizeMinUnit: SizeUnit = .MB; @Published var sizeMaxUnit: SizeUnit = .MB
    @Published var isoMin = ""; @Published var isoMax = ""
    @Published var focalMin = ""; @Published var focalMax = ""
    @Published var apertureMin = ""; @Published var apertureMax = ""
    @Published var shutterMin = ""; @Published var shutterMax = ""
    @Published var ratingChoice: RatingChoice = .any

    private weak var library: LibraryModel?
    private(set) var controller: LibraryFilterController?
    private var observer: Task<Void, Never>?
    private var fingerprint: String?
    private(set) var sourceCollection: PhotoCollectionDescriptor?
    private var metadataRevision: UInt64?
    private var lastEdgeDemand: EdgeDemandKey?
    private var installedRegistration: LibraryFilterRegistration?
    private var installingRegistration: LibraryFilterRegistration?
    private var applyToken = UUID()
    /// The descriptor of a filter waiting to be installed: one rebuilt on a changed source timeline,
    /// or a stacked view. It replaces what is shown once the scan has read the cached pages, so the
    /// view never shows a partial result.
    private var pendingDescriptor: PhotoCollectionDescriptor?
    private var networkAllowed: Bool?
    /// The stacking from Settings and the toolbar; it applies with or without filter criteria.
    private var stacking: StackingRule?

    /// Whether a derived collection (criteria, stacking or both) is installed.
    var isActive: Bool { activeCollection != nil }
    /// Whether filter criteria are applied, as opposed to stacking alone.
    var hasCriteria: Bool { !committed.isEmpty }
    private var effectiveFilter: LibraryFilter {
        var filter = committed
        filter.stacking = stacking
        return filter
    }
    var isReady: Bool { controller != nil }
    var activeCount: Int { committed.activeCriterionCount }
    var canApply: Bool { validateFields().isEmpty }
    var coverageText: String {
        if progress.isDiscoveringCachedPages { return "Searching cached pages…" }
        if progress.total > 0 && progress.verified == progress.total { return "All \(progress.total) sections loaded" }
        return "Options from \(progress.indexed) cached or loaded sections; \(progress.verified) verified"
    }
    /// Whether a view that only stacks still has days to read, so an empty one is not yet known to be empty.
    var isLoadingStackedView: Bool { !hasCriteria && progress.processed < progress.total }
    /// Nil when every section that was read loaded.
    var failureText: String? {
        switch progress.failed {
        case 0: nil
        case 1: "1 section could not be loaded"
        default: "\(progress.failed) sections could not be loaded"
        }
    }
    var statusText: String {
        let matches = progress.matchCount ?? 0
        return "\(matches) Matches · \(progress.processed)/\(progress.total) Sections"
    }

    func togglePresentation() {
        draft = committed
        opensAtToolbarButton = true
        isPresented.toggle()
    }

    /// Opens the filter from the toolbar's overflow menu, once that menu has closed.
    func presentFromOverflowMenu() {
        draft = committed
        isPresented = false
        opensAtToolbarButton = false
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.isPresented = true }
        }
    }

    func activeCollection(for source: PhotoCollectionDescriptor?) -> PhotoCollectionDescriptor? {
        source == sourceCollection ? activeCollection : nil
    }

    func configure(library: LibraryModel, source: PhotoCollectionDescriptor?) {
        self.library = library
        let changedSource = sourceCollection != source
        let resetMetadata = metadataRevision != nil && metadataRevision != library.metadataInvalidationRevision
        if changedSource || resetMetadata {
            let previousController = releaseController()
            sourceCollection = source
            Task { await previousController?.shutdown() }
        }
        guard let source, let snapshot = library.snapshot(for: source), let repository = library.repository else { return }
        let verified = library.timelineVerified(for: source)
        let next = snapshot.fingerprint
        let rebuild = fingerprint != next || metadataRevision != library.metadataInvalidationRevision
        if !rebuild, let controller, networkAllowed != verified {
            networkAllowed = verified
            Task { await controller.setNetworkAllowed(verified) }
        }
        guard rebuild else { return }
        let previousController = controller
        observer?.cancel()
        // An applied filter stays installed until its rebuilt replacement is ready.
        let rebasing = activeCollection != nil && effectiveFilter.derivesCollection
        if rebasing {
            applyToken = UUID()
            installingRegistration = nil
            lastEdgeDemand = nil
            pendingDescriptor = nil
            validationErrors["scan"] = nil
        } else {
            detachActiveFilter()
        }
        Task { await previousController?.shutdown() }
        fingerprint = next
        metadataRevision = library.metadataInvalidationRevision
        networkAllowed = verified
        let controller = LibraryFilterController(repository: repository, snapshot: snapshot, sourceCollection: source,
                                                 networkAllowed: verified)
        self.controller = controller
        observer = Task { [weak self] in
            for await event in await controller.observe() {
                guard !Task.isCancelled else { return }
                await self?.receive(event)
            }
        }
        Task { await controller.indexCachedPages() }
        if effectiveFilter.derivesCollection {
            start(effectiveFilter, on: controller, rebasing: rebasing || stacking != nil)
        }
    }

    /// Drops the applied filter, the criteria and the controller, which the caller shuts down.
    /// Observing keeps the controller alive, so the observer ends with it.
    private func releaseController() -> LibraryFilterController? {
        observer?.cancel(); observer = nil
        detachActiveFilter()
        resetCriteria()
        catalog = LibraryFilterCatalog()
        progress = TimelineSectionLoadProgress(total: 0, processed: 0, verified: 0, provisional: 0,
                                               failed: 0, remaining: 0, currentSectionLabel: nil,
                                               matchCount: nil, state: .idle, failures: [])
        fingerprint = nil
        metadataRevision = nil
        defer { controller = nil }
        return controller
    }

    /// Ends filtering with its account and waits until the controller has stopped.
    func end() async {
        let previousController = releaseController()
        sourceCollection = nil
        await previousController?.shutdown()
    }

    /// Applies the stacking rule, or turns stacking off with nil.
    func setStacking(_ rule: StackingRule?) {
        guard rule != stacking else { return }
        stacking = rule
        restartEffectiveFilter()
    }

    /// Starts the criteria and stacking now in effect, or detaches when neither applies.
    /// A stacked view replaces the shown collection only once cached pages are read.
    private func restartEffectiveFilter() {
        let filter = effectiveFilter
        guard filter.derivesCollection else { carrySelectionToSource(); detachActiveFilter(); return }
        guard let controller else { return }
        start(filter, on: controller, rebasing: stacking != nil)
    }

    func apply() {
        validationErrors = validateFields()
        guard validationErrors.isEmpty else { return }
        guard let controller else {
            validationErrors["Collection"] = "Collection metadata is still loading."
            return
        }
        var filter = draft
        filter.filename = filenameSearch
        filter.megapixels = range(megapixelsMin, megapixelsMax, parser: parsePositive)
        filter.bytes = byteRange()
        filter.iso = range(isoMin, isoMax, parser: parsePositiveInteger)
        filter.focalLengthMM = range(focalMin, focalMax, parser: parsePositive)
        filter.aperture = range(apertureMin, apertureMax, parser: parseAperture)
        filter.exposureSeconds = range(shutterMin, shutterMax, parser: parseShutter)
        filter.rating = ratingChoice.range
        if filter.isEmpty { clear(); isPresented = false; return }
        committed = filter
        isPresented = false
        start(effectiveFilter, on: controller)
    }

    private func start(_ filter: LibraryFilter, on controller: LibraryFilterController, rebasing: Bool = false) {
        let token = UUID()
        applyToken = token
        pendingDescriptor = nil
        Task {
            let registration = await controller.apply(filter)
            guard applyToken == token else { return }
            if rebasing {
                pendingDescriptor = registration.descriptor
            } else {
                await install(registration)
            }
            guard applyToken == token else { return }
            await receive(await controller.currentEvent())
        }
    }

    /// Removes the filter criteria; stacking, if on, continues without them.
    func clear() {
        resetCriteria()
        restartEffectiveFilter()
    }

    private func resetCriteria() {
        committed = LibraryFilter()
        draft = LibraryFilter()
        filenameText = ""; filenameUsesRegularExpression = false
        megapixelsMin = ""; megapixelsMax = ""; sizeMin = ""; sizeMax = ""
        isoMin = ""; isoMax = ""; focalMin = ""; focalMax = ""
        apertureMin = ""; apertureMax = ""; shutterMin = ""; shutterMax = ""
        sizeMinUnit = .MB; sizeMaxUnit = .MB
        ratingChoice = .any
        validationErrors = [:]
    }

    /// The shown collection's selection, by item and by source location, to carry into the
    /// collection that replaces it. A selected stack carries only its shown file.
    private struct CarriedSelection {
        struct Location: Hashable { let section: Int; let offset: Int }
        var ids: Set<Int64> = []
        var locations: Set<Location> = []
        /// The source snapshot the locations refer to.
        var sourceFingerprint: String
    }

    private func carriedSelection() -> CarriedSelection? {
        guard let library, let source = sourceCollection else { return nil }
        if let shown = activeCollection {
            guard let registration = installedRegistration, registration.descriptor == shown else { return nil }
            let state = library.selectionState(for: shown)
            guard state.descriptorFingerprint == registration.snapshot.fingerprint else { return nil }
            let references = registration.referencesBySection.flatMap { $0 }
            let selected = state.selection.indexes.compactMap { references.indices.contains($0) ? references[$0] : nil }
            return CarriedSelection(ids: Set(selected.map(\.itemID)),
                                    locations: Set(selected.map { .init(section: $0.sourceSectionIndex, offset: $0.sourcePageOffset) }),
                                    sourceFingerprint: registration.sourceFingerprint)
        }
        guard let snapshot = library.snapshot(for: source) else { return nil }
        let index = LibraryIndex(snapshot: snapshot)
        let state = library.selectionState(for: source)
        guard state.descriptorFingerprint == index.fingerprint else { return nil }
        let locations = state.selection.indexes.compactMap { index.location(forOrdinal: $0) }
        return CarriedSelection(locations: Set(locations.map { .init(section: $0.sectionIndex, offset: $0.pageOffset) }),
                                sourceFingerprint: index.fingerprint)
    }

    /// Selects each item of `registration` whose shown file or hidden stack file was selected.
    private func selectionState(carrying selected: CarriedSelection,
                                into registration: LibraryFilterRegistration) -> BrowserSelectionState {
        let usesLocations = selected.sourceFingerprint == registration.sourceFingerprint
        func isSelected(_ reference: LibraryFilterReference) -> Bool {
            selected.ids.contains(reference.itemID) || (usesLocations && selected.locations.contains(
                .init(section: reference.sourceSectionIndex, offset: reference.sourcePageOffset)))
        }
        var ordinals = IndexSet()
        for (ordinal, reference) in registration.referencesBySection.joined().enumerated()
            where isSelected(reference) || (registration.stackMembers[reference.itemID] ?? []).contains(where: isSelected) {
            ordinals.insert(ordinal)
        }
        var state = BrowserSelectionState()
        state.bind(to: registration.snapshot.fingerprint)
        state.selection.replace(with: ordinals)
        return state
    }

    /// Before the filter detaches, selects in the source what was selected in the filter.
    private func carrySelectionToSource() {
        guard activeCollection != nil, let library, let source = sourceCollection,
              let selected = carriedSelection(), let snapshot = library.snapshot(for: source) else { return }
        let index = LibraryIndex(snapshot: snapshot)
        guard selected.sourceFingerprint == index.fingerprint else { return }
        var state = BrowserSelectionState()
        state.bind(to: index.fingerprint)
        state.selection.replace(with: IndexSet(selected.locations.compactMap {
            index.ordinal(sectionIndex: $0.section, pageOffset: $0.offset)
        }))
        state.carriedFrom = activeCollection
        library.setSelectionState(state, for: source)
    }

    private func detachActiveFilter() {
        applyToken = UUID()
        pendingDescriptor = nil
        if let descriptor = activeCollection, let repository = library?.repository {
            Task { await repository.unregisterLibraryFilter(descriptor) }
            library?.unregisterSessionCollection(descriptor)
        }
        activeCollection = nil
        installedRegistration = nil
        installingRegistration = nil
        lastEdgeDemand = nil
        let currentController = controller
        Task { await currentController?.unregisterFilter() }
    }

    func loadInitialBatch() { Task { await controller?.loadInitialBatch() } }
    func retryFailed() { Task { await controller?.retryFailed() } }
    func edgeDemand(syntheticSectionIndices: [Int], direction: LibraryFilterScanDirection,
                    userScrollGeneration: UInt64) {
        let key = EdgeDemandKey(collection: activeCollection, direction: direction, sections: syntheticSectionIndices.sorted(),
                                generation: userScrollGeneration)
        guard key != lastEdgeDemand else { return }
        lastEdgeDemand = key
        Task {
            await controller?.demandVisibleResultSections(syntheticSectionIndices,
                                                          direction: direction,
                                                          userScrollGeneration: userScrollGeneration)
        }
    }
    private func receive(_ event: LibraryFilterControllerEvent) async {
        catalog = event.catalog
        progress = event.progress
        guard let registration = event.registration else { return }
        if activeCollection == registration.descriptor {
            await install(registration)
        } else if registration.descriptor == pendingDescriptor, !event.progress.isDiscoveringCachedPages {
            pendingDescriptor = nil
            await install(registration)
        }
    }

    private func install(_ registration: LibraryFilterRegistration) async {
        guard let library, let repository = library.repository else { return }
        guard !registration.hasSameContent(as: installedRegistration),
              !registration.hasSameContent(as: installingRegistration) else { return }
        for newer in [installedRegistration, installingRegistration].compactMap({ $0 })
            where newer.descriptor == registration.descriptor && newer.revision > registration.revision { return }
        let token = applyToken
        installingRegistration = registration
        defer {
            if registration.hasSameContent(as: installingRegistration) {
                installingRegistration = nil
            }
        }
        do {
            let authority: PhotoSelectionAuthority
            if activeCollection == registration.descriptor {
                authority = try await repository.replaceLibraryFilterSnapshot(registration)
            } else {
                authority = try await repository.registerLibraryFilter(registration)
            }
            guard token == applyToken,
                  installingRegistration?.descriptor == registration.descriptor,
                  installingRegistration?.revision == registration.revision else {
                if activeCollection != registration.descriptor && installingRegistration?.descriptor != registration.descriptor {
                    await repository.unregisterLibraryFilter(registration.descriptor)
                }
                return
            }
            if activeCollection != registration.descriptor, let selected = carriedSelection() {
                var state = selectionState(carrying: selected, into: registration)
                state.carriedFrom = activeCollection ?? sourceCollection
                library.setSelectionState(state, for: registration.descriptor)
            }
            // The replaced filter goes only now, so a rebase never shows the unfiltered source.
            if let old = activeCollection, old != registration.descriptor {
                await repository.unregisterLibraryFilter(old)
                library.unregisterSessionCollection(old)
            }
            activeCollection = registration.descriptor
            library.registerSessionCollection(registration.descriptor, snapshot: registration.snapshot,
                                              authority: authority, source: registration.sourceCollection,
                                              filterMembership: registration.referencesBySection.map { $0.map(\.itemID) },
                                              filterAuthority: registration.referencesBySection.map { $0.map(\.sourceVerified) },
                                              stackMembers: registration.stackMembers.mapValues { $0.map(\.itemID) },
                                              stackSummaries: registration.stackSummaries,
                                              onlyStacks: registration.filter.isEmpty)
            installedRegistration = registration
            validationErrors["scan"] = nil
        } catch {
            validationErrors["scan"] = reportedFailure(error, operation: "Filter scan")
        }
    }

    private func validateFields() -> [String: String] {
        var errors: [String: String] = [:]
        if !filenameSearch.isValid { errors["Filename"] = "Enter a valid regular expression." }
        validate("Megapixels", megapixelsMin, megapixelsMax, parser: parsePositive, into: &errors)
        errors["Size"] = sizeError
        validate("ISO", isoMin, isoMax, parser: parsePositiveInteger, into: &errors)
        validate("Focal Length", focalMin, focalMax, parser: parsePositive, into: &errors)
        validate("Aperture", apertureMin, apertureMax, parser: parseAperture, into: &errors)
        validate("Shutter Speed", shutterMin, shutterMax, parser: parseShutter, into: &errors)
        return errors
    }

    private var filenameSearch: FilenameSearch {
        FilenameSearch(filenameText, mode: filenameUsesRegularExpression ? .regularExpression : .text)
    }

    private func validate(_ name: String, _ minimum: String, _ maximum: String,
                          parser: (String) -> Double?, into errors: inout [String: String]) {
        let min = minimum.isEmpty ? nil : parser(minimum), max = maximum.isEmpty ? nil : parser(maximum)
        if (!minimum.isEmpty && min == nil) || (!maximum.isEmpty && max == nil) { errors[name] = "Enter a positive number." }
        else if let min, let max, min > max { errors[name] = "Minimum must not exceed maximum." }
    }

    private func range(_ min: String, _ max: String,
                       parser: (String) -> Double?) -> OptionalNumericRange<Double> {
        .init(minimum: min.isEmpty ? nil : parser(min), maximum: max.isEmpty ? nil : parser(max))
    }
    /// Why the size bounds cannot be applied. Their units differ, so they compare as bytes.
    private var sizeError: String? {
        for text in [sizeMin, sizeMax] where !text.isEmpty && parsePositive(text) == nil { return "Enter a positive number." }
        let range = byteRange()
        if (!sizeMin.isEmpty && range.minimum == nil) || (!sizeMax.isEmpty && range.maximum == nil) { return "Enter a smaller size." }
        if let minimum = range.minimum, let maximum = range.maximum, minimum > maximum { return "Minimum must not exceed maximum." }
        return nil
    }
    private func byteRange() -> OptionalNumericRange<Int64> {
        .init(minimum: bytes(sizeMin, sizeMinUnit), maximum: bytes(sizeMax, sizeMaxUnit))
    }
    /// Nil without a positive number, or when the size does not fit in `Int64`.
    private func bytes(_ text: String, _ unit: SizeUnit) -> Int64? {
        guard let number = parsePositive(text) else { return nil }
        let multiplier: Double = unit == .KB ? 1_000 : unit == .MB ? 1_000_000 : 1_000_000_000
        return Int64(exactly: (number * multiplier).rounded())
    }
    private func parsePositive(_ text: String) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite, value > 0 else { return nil }
        return value
    }
    private func parsePositiveInteger(_ text: String) -> Double? {
        guard let value = parsePositive(text), value.rounded() == value else { return nil }
        return value
    }
    private func parseAperture(_ text: String) -> Double? {
        var text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("f/") { text.removeFirst(2) } else if text.hasPrefix("f") { text.removeFirst() }
        return parsePositive(text)
    }
    private func parseShutter(_ text: String) -> Double? {
        var text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasSuffix("s") { text.removeLast(); text = text.trimmingCharacters(in: .whitespaces) }
        let pieces = text.split(separator: "/", omittingEmptySubsequences: false)
        if pieces.count == 2, let a = Double(pieces[0]), let b = Double(pieces[1]), b != 0 {
            let value = a / b; return value.isFinite && value > 0 ? value : nil
        }
        return parsePositive(text)
    }
}

private struct EdgeDemandKey: Equatable {
    let collection: PhotoCollectionDescriptor?
    let direction: LibraryFilterScanDirection
    let sections: [Int]
    let generation: UInt64
}

private extension LibraryFilterRegistration {
    func hasSameContent(as other: LibraryFilterRegistration?) -> Bool {
        guard let other else { return false }
        return descriptor == other.descriptor
            && snapshot.sections == other.snapshot.sections
            && referencesBySection == other.referencesBySection
            && stackMembers == other.stackMembers
            && stackSummaries == other.stackSummaries
            && filter == other.filter
    }
}
