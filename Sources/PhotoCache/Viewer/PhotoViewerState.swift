import Foundation
import SynologyAPI

public struct PhotoViewerLocation: Sendable, Equatable, Hashable {
    public let sectionIndex: Int
    public let pageOffset: Int
    public let ordinal: Int

    public init(sectionIndex: Int, pageOffset: Int, ordinal: Int) {
        self.sectionIndex = sectionIndex
        self.pageOffset = pageOffset
        self.ordinal = ordinal
    }
}

/// The grid supplies the exact page coordinate because a visual row may span API pages.
public struct PhotoViewerSeed: Sendable {
    public let sectionIndex: Int
    public let pageOffset: Int
    public let item: PhotoItem
    public let page: [PhotoItem]?
    public let pageVerified: Bool

    public init(sectionIndex: Int, pageOffset: Int, item: PhotoItem,
                page: [PhotoItem]? = nil, pageVerified: Bool = false) {
        self.sectionIndex = sectionIndex
        self.pageOffset = pageOffset
        self.item = item
        self.page = page
        self.pageVerified = pageVerified
    }

    /// Where an open viewer continues in a rebuilt index: at the item's place in its day,
    /// or at the nearest position when that day is gone; nil when the index is empty. The page
    /// load then finds the item by ID, or settles on the nearest item when it is gone.
    /// `source` is the collection whose timeline lists the item, a filter's underlying one included.
    public static func relocated(_ item: PhotoItem, at location: PhotoViewerLocation,
                                 in source: PhotoCollectionDescriptor,
                                 from previous: LibraryIndex, to index: LibraryIndex) -> PhotoViewerSeed? {
        guard index.totalCount > 0 else { return nil }
        let day = source.membershipDayID(for: item)
        let ordinal: Int
        if let start = index.dayStart(day), index.dayCount(day) > 0 {
            let old = previous.location(forOrdinal: location.ordinal)
            let dayOffset = old?.dayID == day ? old?.dayOffset ?? 0 : 0
            ordinal = start + min(dayOffset, index.dayCount(day) - 1)
        } else {
            ordinal = min(max(0, location.ordinal), index.totalCount - 1)
        }
        guard let target = index.location(forOrdinal: ordinal) else { return nil }
        return PhotoViewerSeed(sectionIndex: target.sectionIndex, pageOffset: target.pageOffset, item: item)
    }
}

public struct PhotoViewerSelection: Sendable, Equatable {
    public let generation: UInt64
    public let itemID: Int64?

    public init(generation: UInt64, itemID: Int64?) {
        self.generation = generation
        self.itemID = itemID
    }
}

public struct PhotoViewerNeighbor: Sendable, Equatable {
    public let itemID: Int64
    public let thumbnailIdentity: String
    public let thumbnailData: Data?
    public let largePreviewData: Data?
    public let isLivePhoto: Bool

    public init(itemID: Int64, thumbnailIdentity: String,
                thumbnailData: Data?, largePreviewData: Data? = nil, isLivePhoto: Bool) {
        self.itemID = itemID
        self.thumbnailIdentity = thumbnailIdentity
        self.thumbnailData = thumbnailData
        self.largePreviewData = largePreviewData
        self.isLivePhoto = isLivePhoto
    }
}

public struct PhotoViewerFilmstripItem: Sendable {
    public let ordinal: Int
    public let neighbor: PhotoViewerNeighbor?
    public let item: PhotoItem?
}

public enum PhotoViewerResourceStatus: Sendable, Equatable {
    case idle
    case loading
    /// Cached data remains usable when its attempted validation fails.
    case ready(verified: Bool, validationFailure: String?)
    case failure(String)
    case unsupported(String)
}

/// The final image the viewer loads for a photo. Downloads, drags and edits always use originals.
public enum ViewerImageQuality: String, CaseIterable, Sendable, Hashable {
    /// The large preview is the final image; originals are not loaded.
    case large
    /// The large preview while the original loads.
    case largeThenOriginal
    /// Only the original; the configured thumbnail shows while it loads.
    case original

    public var displayName: String {
        switch self {
        case .large: "Large"
        case .largeThenOriginal: "Large, then Original"
        case .original: "Original"
        }
    }
}

/// Why the large preview is the best image the viewer shows for an item.
public enum FullImageLimit: Sendable, Equatable {
    /// Photo quality, or RAW quality for a RAW file, is set to Large, so originals are not loaded.
    case qualitySetting
    /// The account may only view the photo, so the NAS withholds its original.
    case viewOnly
    /// The NAS refused the original without the folder or album saying why.
    case refused
    /// Originals of albums shared with the account are not loaded, although downloading is allowed.
    case sharedAlbum
}

public struct PhotoViewerState: Sendable {
    public var contentScope: PhotoContentScope = .space(.personal)
    public let selection: PhotoViewerSelection
    public let desiredLocation: PhotoViewerLocation
    public let item: PhotoItem?
    public let metadataVerified: Bool
    public let thumbnailData: Data?
    public let thumbnailIsLargePreview: Bool
    public let fullImageData: Data?
    public let videoResource: VideoPlaybackResource?
    public let metadataStatus: PhotoViewerResourceStatus
    public let thumbnailStatus: PhotoViewerResourceStatus
    public let fullImageStatus: PhotoViewerResourceStatus
    public let isLoadingLargePreview: Bool
    public let canNavigatePrevious: Bool
    public let canNavigateNext: Bool
    public let allowNetwork: Bool
    public let favoriteUpdating: Bool
    public let favoriteFailure: String?
    public let isClosed: Bool
    public let thumbnailIdentity: String?
    public let previousNeighbor: PhotoViewerNeighbor?
    public let nextNeighbor: PhotoViewerNeighbor?
    public let thumbnailLookahead: [PhotoViewerNeighbor]
    public let filmstrip: [PhotoViewerFilmstripItem]
    /// Set when the original is not shown and the large preview is the best image.
    public var fullImageLimit: FullImageLimit? = nil
}
