import MapKit
import Network
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

@MainActor
final class MapBrowserModel: ObservableObject {
    enum Status: Equatable {
        case idle
        case cachedUnverified
        case building(scanned: Int, total: Int?)
        case ready
        case failed(String)
    }

    @Published private(set) var space: PhotoSpace = .personal
    @Published private(set) var status: Status = .idle
    @Published private(set) var groups: [MapClusterGroup] = []
    @Published private(set) var locatedCount = 0
    @Published var camera: MapCameraPosition = .automatic
    @Published private(set) var records: [MapPhotoRecord] = []
    @Published private(set) var thumbnailsByID: [Int64: ThumbnailInfo] = [:]
    private(set) var locationRevision: LocationIndexRevision?

    /// Minimum on-screen distance between pins, in points.
    private static let pinPitch: CGFloat = 52

    private var repository: CachedPhotosRepository?
    private var projectionTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?
    /// Readable for tests.
    private(set) var reclusterTask: Task<Void, Never>?
    private var recordIndices: [Int64: Int] = [:]
    private var currentRegion: MKCoordinateRegion?
    private var currentCamera: MapCamera?
    private var viewSize: CGSize = .zero
    private var hasFitInitialCamera = false
    private var retryTask: Task<Void, Never>?
    private var retryDelay: Duration = MapBrowserModel.firstRetryDelay
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable = true
    private var networkReturns = 0
    private static let firstRetryDelay: Duration = .seconds(15)
    private static let maximumRetryDelay: Duration = .seconds(300)

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                if available && !self.networkAvailable { self.networkReturns += 1 }
                self.networkAvailable = available
            }
        }
        pathMonitor.start(queue: .main)
    }

    /// Subscribes to the shared location index once. Later calls are ignored unless
    /// `retry()` reset the subscription after a failure.
    func start(repository: CachedPhotosRepository?, space: PhotoSpace) {
        if self.space != space {
            stopObservingProjection()
            invalidateMetadata(restart: false)
            self.space = space
            currentRegion = nil
            currentCamera = nil
            hasFitInitialCamera = false
            camera = .automatic
        }
        if let repository { self.repository = repository }
        guard let repository = self.repository else { return }
        if projectionTask == nil {
            projectionTask = Task { [weak self] in
                for await event in await repository.locationIndexChanges(space: space) {
                    guard !Task.isCancelled else { return }
                    self?.receive(event)
                }
            }
        }
        guard indexTask == nil else { return }
        indexTask = Task { [weak self] in
            for await event in await repository.locationIndex(space: space) {
                guard !Task.isCancelled else { return }
                self?.receive(event)
            }
            guard !Task.isCancelled else { return }
            self?.indexFinished()
        }
    }

    deinit { projectionTask?.cancel(); retryTask?.cancel(); pathMonitor.cancel() }

    private var indexRunning: Bool { indexTask != nil }

    private func indexFinished() {
        indexTask = nil
        if status == .ready { retryDelay = Self.firstRetryDelay } else { scheduleAutomaticRetry() }
    }

    /// Verification is retried without user action whenever the index stream ended
    /// unverified or failed: after a backoff, or as soon as the network path returns.
    private func scheduleAutomaticRetry() {
        guard retryTask == nil, repository != nil else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maximumRetryDelay)
        let returns = networkReturns
        retryTask = Task { [weak self] in
            let deadline = ContinuousClock.now + delay
            while !Task.isCancelled, ContinuousClock.now < deadline, self?.networkReturns == returns {
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            guard !self.indexRunning, self.status != .ready else { return }
            self.restartIndex()
        }
    }

    func stopObservingProjection() {
        projectionTask?.cancel()
        projectionTask = nil
    }

    func retry() {
        retryDelay = Self.firstRetryDelay
        restartIndex()
    }

    private func restartIndex() {
        retryTask?.cancel()
        retryTask = nil
        indexTask?.cancel()
        indexTask = nil
        status = .idle
        start(repository: repository, space: space)
    }

    /// Releases every metadata-derived value while preserving the user's camera.
    func invalidateMetadata(restart: Bool) {
        retryTask?.cancel()
        retryTask = nil
        retryDelay = Self.firstRetryDelay
        indexTask?.cancel()
        indexTask = nil
        reclusterTask?.cancel()
        reclusterTask = nil
        status = .idle
        groups = []
        locatedCount = 0
        records = []
        thumbnailsByID = [:]
        recordIndices = [:]
        locationRevision = nil
        hasFitInitialCamera = currentRegion != nil
        if restart { start(repository: repository, space: space) }
    }

    /// Debounced recluster for a user-driven camera change. The full camera is kept
    /// so the map reopens at the same position, zoom, rotation, and pitch after a
    /// filtered collection closes.
    func cameraChanged(to region: MKCoordinateRegion, camera mapCamera: MapCamera, viewSize: CGSize) {
        guard region.center.latitude.isFinite, region.center.longitude.isFinite,
              region.span.latitudeDelta.isFinite, region.span.longitudeDelta.isFinite,
              region.span.latitudeDelta > 0, region.span.longitudeDelta > 0 else { return }
        self.viewSize = viewSize
        currentRegion = region
        if !Self.isApproximatelyEqual(mapCamera, currentCamera) {
            currentCamera = mapCamera
            camera = .camera(mapCamera)
        }
        scheduleRecluster(region: Self.mapRegion(from: region),
                          minimumCellSpan: minimumCellSpan(for: region),
                          delay: .milliseconds(120))
    }

    /// A window resize changes the on-screen radius without a camera change.
    func viewSizeChanged(to size: CGSize) {
        viewSize = size
        guard let region = currentRegion else { return }
        scheduleRecluster(region: Self.mapRegion(from: region),
                          minimumCellSpan: minimumCellSpan(for: region),
                          delay: .milliseconds(120))
    }

    /// The records behind a pin's member IDs, preserving the requested order.
    func records(for ids: [Int64]) -> [MapPhotoRecord] {
        ids.compactMap { id in recordIndices[id].map { records[$0] } }
    }

    func filterSelection(for ids: [Int64]) -> (ids: [Int64], revision: LocationIndexRevision)? {
        guard let locationRevision else { return nil }
        let available = ids.filter { recordIndices[$0] != nil }
        guard !available.isEmpty else { return nil }
        return (available, locationRevision)
    }

    func thumbnail(for record: MapPhotoRecord) -> ThumbnailInfo? {
        thumbnailsByID[record.id]
    }

    /// Internal for tests.
    func receive(_ event: LocationIndexEvent) {
        switch event {
        case .cached(let value):
            locationRevision = value.revision
            apply(value.records)
            status = .cachedUnverified
        case .progress(let scanned, let total):
            status = .building(scanned: scanned, total: total)
        case .completed(let value, let verified):
            locationRevision = value.revision
            apply(value.records)
            status = verified ? .ready : .cachedUnverified
            // A projection change after the index finished can withdraw verification.
            if !verified && !indexRunning { scheduleAutomaticRetry() }
        case .failure(let message):
            status = .failed(message)
        }
    }

    private func apply(_ locationRecords: [PhotoLocationRecord]) {
        let mapped = locationRecords.map {
            MapPhotoRecord(id: $0.id, time: $0.time, coordinate: $0.coordinate)
        }
        records = mapped
        locatedCount = mapped.count
        thumbnailsByID = Dictionary(locationRecords.compactMap { record in
            record.thumbnail.map { (record.id, $0) }
        }, uniquingKeysWith: { _, last in last })
        recordIndices = Dictionary(mapped.enumerated().map {
            ($0.element.id, $0.offset)
        }, uniquingKeysWith: { _, last in last })
        guard !mapped.isEmpty else {
            reclusterTask?.cancel()
            reclusterTask = nil
            groups = []
            return
        }
        if !hasFitInitialCamera {
            hasFitInitialCamera = true
            let region = Self.boundingRegion(for: mapped)
            currentRegion = region
            camera = .region(region)
            scheduleRecluster(region: Self.mapRegion(from: region),
                              minimumCellSpan: minimumCellSpan(for: region), delay: .zero)
        } else if let currentRegion {
            scheduleRecluster(region: Self.mapRegion(from: currentRegion),
                              minimumCellSpan: minimumCellSpan(for: currentRegion), delay: .zero)
        }
    }

    private func scheduleRecluster(region: MapRegion, minimumCellSpan: MapCellSpan?,
                                   delay: Duration) {
        reclusterTask?.cancel()
        let snapshot = records
        guard !snapshot.isEmpty else {
            groups = []
            return
        }
        reclusterTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                MapClusterBuilder.groups(records: snapshot, in: region,
                                         minimumCellSpan: minimumCellSpan)
            }
            let computed = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            self?.groups = computed
        }
    }

    /// The cluster radius that keeps pins roughly one pin-width apart on screen.
    private func minimumCellSpan(for region: MKCoordinateRegion) -> MapCellSpan? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        return MapCellSpan(
            latitude: region.span.latitudeDelta * Double(Self.pinPitch) / Double(viewSize.height),
            longitude: region.span.longitudeDelta * Double(Self.pinPitch) / Double(viewSize.width))
    }

    private static func boundingRegion(for records: [MapPhotoRecord]) -> MKCoordinateRegion {
        var minimumLatitude = 90.0
        var maximumLatitude = -90.0
        for record in records {
            minimumLatitude = min(minimumLatitude, record.coordinate.latitude)
            maximumLatitude = max(maximumLatitude, record.coordinate.latitude)
        }
        let longitudes = longitudeInterval(records.map(\.coordinate.longitude))
        let latitudeDelta = min(max((maximumLatitude - minimumLatitude) * 1.2, 0.01), 180)
        let longitudeDelta = min(max(longitudes.span * 1.2, 0.01), 360)
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minimumLatitude + maximumLatitude) / 2,
                                           longitude: longitudes.center),
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta))
    }

    /// The shortest interval around the globe that holds every longitude: all but the widest gap.
    private static func longitudeInterval(_ values: [Double]) -> (center: Double, span: Double) {
        let sorted = values.sorted()
        guard let first = sorted.first, let last = sorted.last else { return (0, 0) }
        var start = first
        var widestGap = first + 360 - last
        for (west, east) in zip(sorted, sorted.dropFirst()) where east - west > widestGap {
            widestGap = east - west
            start = east
        }
        let span = max(0, 360 - widestGap)
        let center = start + span / 2
        return (center > 180 ? center - 360 : center, span)
    }

    private static func mapRegion(from region: MKCoordinateRegion) -> MapRegion {
        MapRegion(center: PhotoCoordinate(latitude: region.center.latitude,
                                          longitude: region.center.longitude),
                  latitudeDelta: region.span.latitudeDelta,
                  longitudeDelta: region.span.longitudeDelta)
    }

    private static func isApproximatelyEqual(_ lhs: MapCamera, _ rhs: MapCamera?) -> Bool {
        guard let rhs else { return false }
        return abs(lhs.centerCoordinate.latitude - rhs.centerCoordinate.latitude) < 1e-9
            && abs(lhs.centerCoordinate.longitude - rhs.centerCoordinate.longitude) < 1e-9
            && abs(lhs.distance - rhs.distance) < 0.5
            && abs(lhs.heading - rhs.heading) < 0.1
            && abs(lhs.pitch - rhs.pitch) < 0.1
    }
}
