import Foundation

/// A conditional media GET. `data` is nil for a 304 response.
public struct MediaResponse: Sendable {
    public let data: Data?
    public let etag: String?
    public let lastModified: String?
    public var notModified: Bool { data == nil }

    public init(data: Data?, etag: String?, lastModified: String?) {
        self.data = data
        self.etag = etag
        self.lastModified = lastModified
    }
}

public struct VideoRangeResponse: Sendable, Equatable {
    public let data: Data
    public let range: ClosedRange<Int64>
    public let totalLength: Int64
    public let contentType: String
    public let etag: String?
    public let lastModified: String?

    public init(data: Data, range: ClosedRange<Int64>, totalLength: Int64,
                contentType: String, etag: String?, lastModified: String?) {
        self.data = data
        self.range = range
        self.totalLength = totalLength
        self.contentType = contentType
        self.etag = etag
        self.lastModified = lastModified
    }
}

public struct VideoRangeHeader: Sendable, Equatable {
    public let range: ClosedRange<Int64>
    public let totalLength: Int64
    public let contentType: String
    public let etag: String?
    public let lastModified: String?

    public init(range: ClosedRange<Int64>, totalLength: Int64, contentType: String,
                etag: String?, lastModified: String?) {
        self.range = range
        self.totalLength = totalLength
        self.contentType = contentType
        self.etag = etag
        self.lastModified = lastModified
    }
}

public enum VideoRangeEvent: Sendable {
    case header(VideoRangeHeader)
    case bytes(offset: Int64, data: Data)
}

public enum PhotoRotationDirection: String, Codable, Sendable, CaseIterable {
    case clockwise
    case counterClockwise = "counter_clockwise"
}

public struct RegeneratingThumbnailUnit: Sendable, Equatable {
    public let itemID: Int64?
    public let unitID: Int64

    public init(itemID: Int64? = nil, unitID: Int64) {
        self.itemID = itemID
        self.unitID = unitID
    }
}

public struct ConvertedThumbnailFiles: Sendable, Equatable {
    public let sm: Data
    public let m: Data
    public let xl: Data

    public init(sm: Data, m: Data, xl: Data) {
        self.sm = sm
        self.m = m
        self.xl = xl
    }
}

public struct TransferProgress: Sendable, Equatable {
    public let completedBytes: Int64
    public let totalBytes: Int64?

    public init(completedBytes: Int64, totalBytes: Int64?) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes.flatMap { $0 > 0 ? $0 : nil }
    }

    public var fractionCompleted: Double? {
        guard let totalBytes else { return nil }
        return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
    }
}

public enum PhotoDownloadKind: String, Sendable {
    case original = "source"
    case compressedJPEG = "optimized_jpeg"
}

public struct PhotoDownloadResponse: Sendable {
    public let temporaryURL: URL
    public let filename: String
    public init(temporaryURL: URL, filename: String) {
        self.temporaryURL = temporaryURL
        self.filename = filename
    }
}

public enum PhotoUploadDestination: Sendable, Equatable {
    case timeline(PhotoSpace)
    case album(Int64)
    case folder(Int64, space: PhotoSpace)
}

public struct PhotoUploadResult: Sendable, Decodable {
    public let action: String
    public let id: Int64
    public let unitID: Int64
    enum CodingKeys: String, CodingKey { case action, id; case unitID = "unit_id" }
}

/// The account's Shared Space permission. The NAS value `none` is the only one that means no
/// access: folder-only accounts report `entry` and also get API error 801 for the timeline.
public enum SharedSpaceAccess: Sendable, Equatable {
    case noAccess
    case granted
}

/// The account's Synology Photos settings (`Setting.User` v1 `get`).
public struct PhotosUserSettings: Sendable, Equatable {
    public let sharedSpaceAccess: SharedSpaceAccess
    public init(sharedSpaceAccess: SharedSpaceAccess) { self.sharedSpaceAccess = sharedSpaceAccess }
}

public protocol PhotosTransport: Sendable {
    func uploadPhoto(at url: URL, destination: PhotoUploadDestination, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoUploadResult
    func collectionIndex(_ kind: CollectionIndexKind, space: PhotoSpace) async throws -> [CollectionIndexEntry]
    func suggestPeople(prefix: String, space: PhotoSpace) async throws -> [CollectionIndexEntry]
    func renamePerson(id: Int64, name: String, space: PhotoSpace) async throws -> CollectionIndexEntry
    func mergePerson(sourceID: Int64, targetID: Int64, name: String, space: PhotoSpace) async throws -> CollectionIndexEntry
    func folder(id: Int64, space: PhotoSpace) async throws -> FolderSummary
    func folders(parentID: Int64, space: PhotoSpace) async throws -> [FolderSummary]
    func readFolderCatalogBatch(folderID: Int64, offset: Int, limit: Int, space: PhotoSpace) async throws -> [DayTimelineEntry]

    func downloadIncomingPhotos(itemIDs: [Int64], kind: PhotoDownloadKind, reference: String,
                                progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoDownloadResponse
    func login(credentials: SynologyCredentials) async throws
    func logout() async
    func onSessionRenewalFailure(_ handler: @escaping @Sendable (SynologyAPIError) -> Void) async
    func onSessionRenewal(_ handler: @escaping @Sendable (Bool) async -> Void) async
    func renewExpiredSession(idleFor limit: Duration) async
    func onReachabilityChange(_ handler: @escaping @Sendable (Bool) -> Void) async
    func collectionDayCatalog(collection: PhotoCollectionDescriptor, initial: Bool) async throws -> CollectionDayCatalog
    func readCollectionBatch(_ request: CollectionPageRequest, fields: ItemFieldProfile) async throws -> CollectionBatchResult
    func readAlbumCatalogBatch(albumID: Int64, offset: Int, limit: Int) async throws -> [DayTimelineEntry]

    func userProfiles(ids: [Int64]) async throws -> [PhotosUserProfile]
    func profilePhoto(descriptor: String) async throws -> Data
    func albums() async throws -> [AlbumSummary]
    func incomingAlbums() async throws -> [IncomingAlbum]
    func readIncomingAlbumCatalogBatch(reference: String, offset: Int, limit: Int) async throws -> [DayTimelineEntry]
    func readIncomingCollectionBatch(_ request: CollectionPageRequest, reference: String, fields: ItemFieldProfile) async throws -> CollectionBatchResult
    func albumItems(ids: [Int64], albumID: Int64) async throws -> [PhotoItem]
    func incomingItems(ids: [Int64], reference: String) async throws -> [PhotoItem]
    func albumThumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, albumID: Int64) async throws -> Data
    func incomingThumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, reference: String) async throws -> Data
    func addItems(_ itemIDs: [Int64], toSharedAlbumReference reference: String) async throws
    func addableAlbums() async throws -> [AlbumSummary]
    func album(id: Int64) async throws -> AlbumSummary
    func currentPhotosUserID() async throws -> Int64
    /// The account's Photos settings. A new account refuses uploads with API error 117 until
    /// this has been read once.
    func userSettings() async throws -> PhotosUserSettings
    func sharingPrincipals() async throws -> [SharingPrincipal]
    func setAlbumShared(id: Int64, enabled: Bool) async throws -> AlbumSharingReference
    func updateAlbumSharing(reference: String, changes: [SharingPermissionChange], password: SharingPasswordChange, expiration: Int64?) async throws
    func createAlbum(name: String, itemIDs: [Int64]) async throws -> AlbumSummary
    func deleteAlbum(id: Int64) async throws
    func renameAlbum(id: Int64, name: String) async throws
    func addItems(_ itemIDs: [Int64], toAlbum id: Int64) async throws
    func removeItems(_ itemIDs: [Int64], fromAlbum id: Int64) async throws

    /// One page of the whole-library location scan: `Browse.Item` list v7 with no
    /// date bounds, `additional` from `PhotosRequestFields.locationScanAdditional`.
    /// Returns at most `limit` items newest-first; an empty or short page ends the scan.
    func readPersonalInventoryBatch(offset: Int, limit: Int) async throws -> [PhotoItem]
    /// `Browse.Diff` for Personal Space, `FotoTeam.Browse.Diff` for Shared Space; each space has its own cursor.
    func diffVersion(space: PhotoSpace) async throws -> DiffCursor
    func changes(since cursor: DiffCursor, space: PhotoSpace) async throws -> PhotoDiff
    /// Personal Space `Diff.list_user_event` v7: favorite changes, which the item feed omits.
    func userEvents(since cursor: DiffCursor) async throws -> UserEventDiff

    func items(ids: [Int64], space: PhotoSpace) async throws -> [PhotoItem]
    /// One rendition's image bytes. Renditions are versioned by `cache_key`, so no HTTP validators are sent.
    func folderThumbnail(folderID: Int64, cacheKey: String, sequence: Int64, space: PhotoSpace) async throws -> Data
    func thumbnail(_ descriptor: ThumbnailInfo, size: ThumbnailSize, space: PhotoSpace) async throws -> Data

    func setRegenerating(itemIDs: [Int64], space: PhotoSpace) async throws -> [RegeneratingThumbnailUnit]
    func restoreFromRegenerating(unitIDs: [Int64], space: PhotoSpace) async throws
    func uploadConvertedThumbnails(unitID: Int64, files: ConvertedThumbnailFiles, space: PhotoSpace,
                                   progress: @escaping @Sendable (TransferProgress) -> Void) async throws

    func fullImage(_ resource: FullImageResource,
                   etag: String?, lastModified: String?) async throws -> MediaResponse
    func fullImage(
        _ resource: FullImageResource, etag: String?, lastModified: String?,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> MediaResponse

    /// `reference` is the sharing reference of an incoming-album resource and nil for space media.
    func streamVideoRange(_ resource: VideoPlaybackResource, range: ClosedRange<Int64>, reference: String?,
                          receive: @escaping @Sendable (VideoRangeEvent) async throws -> Void) async throws
    func setFavorite(itemIDs: [Int64], favorite: Bool, space: PhotoSpace) async throws
    func rotate(itemIDs: [Int64], direction: PhotoRotationDirection, space: PhotoSpace) async throws
    func setRating(itemIDs: [Int64], rating: Int, space: PhotoSpace) async throws
    func createTag(name: String, space: PhotoSpace) async throws -> PhotoTag
    func addTags(_ tagIDs: [Int64], toItems itemIDs: [Int64], space: PhotoSpace) async throws
    func removeTags(_ tagIDs: [Int64], fromItems itemIDs: [Int64], space: PhotoSpace) async throws
    func deleteItems(_ itemIDs: [Int64], space: PhotoSpace) async throws
    func livePhotoMotion(itemID: Int64, space: PhotoSpace) async throws -> VideoPlaybackResource?
    func incomingLivePhotoMotion(itemID: Int64, ownerID: Int64, albumID: Int64, reference: String) async throws -> VideoPlaybackResource?
    func downloadPhotos(itemIDs: [Int64], kind: PhotoDownloadKind, space: PhotoSpace,
                        progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoDownloadResponse

}

extension PhotosTransport {
    /// Ends the server session. Test transports have none.
    public func logout() async {}
    /// Called when renewing an expired session failed for a reason other than reachability,
    /// such as a changed password or a removed trusted device.
    public func onSessionRenewalFailure(_ handler: @escaping @Sendable (SynologyAPIError) -> Void) async {}
    /// Called with `true` when renewing an expired session starts and with `false` when it ends,
    /// before any request that waited for it continues.
    public func onSessionRenewal(_ handler: @escaping @Sendable (Bool) async -> Void) async {}
    /// Renews the session now if it expired and the NAS has not answered for `limit`, so that
    /// the next request does not have to wait for it.
    public func renewExpiredSession(idleFor limit: Duration) async {}
    /// Called with `false` when an authenticated request finds the NAS unreachable, and with
    /// `true` when the NAS answers again. Only changes are reported.
    public func onReachabilityChange(_ handler: @escaping @Sendable (Bool) -> Void) async {}
}
