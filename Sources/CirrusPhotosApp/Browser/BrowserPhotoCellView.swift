import AppKit
import OSLog
import PhotoCache
import SynologyAPI

/// What a browser cell shows and how it loads; the coordinator supplies one per visible item.
@MainActor
struct BrowserPhotoCellContent {
    let item: PhotoItem
    let ordinal: Int
    let repository: CachedPhotosRepository
    let size: ThumbnailSize
    let allowNetwork: Bool
    let collection: PhotoCollectionDescriptor
    let failures: ThumbnailFailureRegistry
    /// The files in the stack this item stands for; 0 outside a stack.
    let stackFileCount: Int
    /// The favorited files of the stack other than the shown one.
    var stackMemberFavorites = 0

    /// Whether the item, or every file of its stack, is a favorite.
    var favoriteMark: BrowserFavoriteMark {
        let favorites = stackMemberFavorites + (item.isFavorite ? 1 : 0)
        if favorites == 0 { return .none }
        return favorites >= max(stackFileCount, 1) ? .all : .some
    }
}

enum BrowserFavoriteMark { case none, some, all }

/// One reusable photo cell of the browser grid: a layer-backed view whose frame is the
/// item's visible (fitted or square) frame in the document. The coordinator keeps a pool
/// of these and reassigns them while scrolling, so scrolling never builds views.
///
/// The decoded thumbnail is the backing layer's contents; badges and the placeholder symbol
/// are sublayers. Pointer input passes through to the document, which owns selection,
/// marquee, drag and menus; only the retry control receives clicks. The view still takes
/// keyboard focus and is the accessibility element and viewer-transition source for its item.
@MainActor
final class BrowserPhotoCellView: NSView, PhotoViewerSourceActivating, PhotoViewerSourceProviding {
    nonisolated static let maxPixel = 520

    let anchor = PhotoViewerSourceAnchor()
    var onSelect: (() -> Void)?
    var onCommand: ((BrowserSelectionCommand) -> Void)?
    var onActivate: ((PhotoViewerSourceAnchor) -> Void)?
    /// Reports a loaded thumbnail's aspect ratio for an item the NAS lists without a resolution.
    var onMeasuredAspectRatio: ((Int64, Double) -> Void)?
    var selected = false
    private(set) var itemID: Int64?
    private var accessibilityTitle = "Open photo"

    /// Aspect-fill in square mode.
    var fillsFrame = false {
        didSet {
            guard oldValue != fillsFrame else { return }
            needsDisplay = true
            layoutBadges()
        }
    }

    private var image: CGImage?
    private var quarterTurns = 0
    private var failed = false { didSet { if oldValue != failed { updatePlaceholder() } } }
    private let rotatedImageLayer = CALayer()
    private let placeholderLayer = CALayer()
    private let favoriteBadge = CALayer()
    private let ratingBadge = CALayer()
    private let ratingText = CATextLayer()
    /// The heart inside the rating badge when both share one badge.
    private let ratingHeart = CALayer()
    private var heartSymbol: CGImage?
    private var stripedHeartSymbol: CGImage?
    private var ellipsisSymbol: CGImage?
    private var heartSize = CGSize(width: 12, height: 11)
    /// What the badges show, kept so a resize can lay them out again.
    private var badgeFavorite = BrowserFavoriteMark.none
    private var badgeRating = 0
    private let durationBadge = CATextLayer()
    private let rawBadge = CALayer()
    private let rawText = CATextLayer()
    private let stackBadge = CALayer()
    private let stackIcon = CALayer()
    private let stackText = CATextLayer()
    private var stackSymbol: CGImage?
    private var stackIconSize = CGSize(width: 12, height: 12)
    private var stackTextSize = CGSize.zero
    private var retryButton: ThumbnailRetryControl?
    private var retryAction: (() -> Void)?

    private var content: BrowserPhotoCellContent?
    private var renditionIdentity: String?
    private var familyIdentity: String?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var loadInterval: OSSignpostIntervalState?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        anchor.attach(self)
        guard let layer else { return }
        layer.cornerRadius = 4
        layer.masksToBounds = true
        rotatedImageLayer.isHidden = true
        rotatedImageLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        placeholderLayer.autoresizingMask = [.layerMinXMargin, .layerMaxXMargin, .layerMinYMargin, .layerMaxYMargin]
        placeholderLayer.contentsGravity = .center
        favoriteBadge.isHidden = true
        favoriteBadge.cornerRadius = 4
        favoriteBadge.contentsGravity = .center
        ratingBadge.isHidden = true
        ratingBadge.cornerRadius = 4
        ratingText.alignmentMode = .center
        ratingText.actions = Self.noActions
        ratingBadge.addSublayer(ratingText)
        ratingHeart.actions = Self.noActions
        ratingHeart.contentsGravity = .center
        ratingBadge.addSublayer(ratingHeart)
        durationBadge.isHidden = true
        durationBadge.cornerRadius = 3
        durationBadge.alignmentMode = .center
        rawBadge.isHidden = true
        rawBadge.cornerRadius = 4
        rawText.alignmentMode = .center
        rawText.actions = Self.noActions
        rawText.string = NSAttributedString(string: "RAW", attributes: [.font: Self.rawFont, .foregroundColor: NSColor.white])
        rawBadge.addSublayer(rawText)
        stackBadge.isHidden = true
        stackBadge.cornerRadius = 4
        stackIcon.actions = Self.noActions
        stackIcon.contentsGravity = .center
        stackText.alignmentMode = .center
        stackText.actions = Self.noActions
        stackBadge.addSublayer(stackIcon)
        stackBadge.addSublayer(stackText)
        for sublayer in [rotatedImageLayer, placeholderLayer, favoriteBadge, ratingBadge, durationBadge, rawBadge, stackBadge] {
            sublayer.actions = Self.noActions
            layer.addSublayer(sublayer)
        }
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Implicit sublayer animations would trail behind cell reuse.
    private static let noActions: [String: any CAAction] = [
        "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(),
        "string": NSNull(), "transform": NSNull(), "backgroundColor": NSNull()
    ]

    // MARK: Content

    /// Shows `content`. Loading restarts only when the rendition identity changes; badges,
    /// rotation, labels and selection update in place.
    func configure(_ content: BrowserPhotoCellContent, selected: Bool) {
        let item = content.item
        let descriptor = item.additional?.thumbnail
        let family = "\(content.collection.rawValue):\(item.id):\(descriptor?.unitID ?? 0):\(descriptor?.cacheKey ?? "missing")"
        let rendition = "\(family):\(content.size.rawValue):\(content.allowNetwork)"
        let repositoryChanged = self.content.map { $0.repository !== content.repository } ?? true
        self.content = content
        self.selected = selected
        itemID = item.id
        accessibilityTitle = "\(item.isVideo ? "Video" : "Photo"): \(item.filename ?? "Untitled")" +
            (item.isRAW ? ", RAW" : "") + (content.stackFileCount > 1 ? ", stack of \(content.stackFileCount) files" : "") +
            [.none: "", .some: ", some files favorite", .all: ", favorite"][content.favoriteMark]! + (item.rating > 0 ? ", rated \(item.rating) of 5 stars" : "")
        setQuarterTurns(item.pendingRotationQuarterTurns)
        updateStackBadge(content.stackFileCount)
        updateBadges(item, favorite: content.favoriteMark)
        guard rendition != renditionIdentity || repositoryChanged else { return }
        if family != familyIdentity { setImage(nil, ns: nil) }
        familyIdentity = family
        renditionIdentity = rendition
        startLoad(content, family: family)
    }

    /// Returns the cell to the pool: no item, no image, no pending work.
    func resetForReuse() {
        cancelLoad()
        content = nil
        renditionIdentity = nil
        familyIdentity = nil
        itemID = nil
        selected = false
        failed = false
        setRetry(nil)
        setImage(nil, ns: nil)
        anchor.clear()
        badgeFavorite = .none
        badgeRating = 0
        favoriteBadge.isHidden = true
        ratingBadge.isHidden = true
        durationBadge.isHidden = true
        rawBadge.isHidden = true
        stackBadge.isHidden = true
    }

    private func setImage(_ cgImage: CGImage?, ns: NSImage?) {
        image = cgImage
        if let cgImage, cgImage.width > 0, cgImage.height > 0, let item = content?.item {
            let resolution = item.additional?.resolution
            if (resolution?.width ?? 0) <= 0 || (resolution?.height ?? 0) <= 0 {
                onMeasuredAspectRatio?(item.id, Double(cgImage.width) / Double(cgImage.height))
            }
        }
        if let itemID { anchor.update(itemID: itemID, image: ns) }
        updatePlaceholder()
        applyImage()
        layoutBadges()
    }

    private func setQuarterTurns(_ turns: Int) {
        guard quarterTurns != turns else { return }
        quarterTurns = turns
        applyImage()
        layoutBadges()
    }

    /// Unrotated images are the backing layer's contents, so they follow the view's own
    /// frame; a pending rotation uses a transformed sublayer instead.
    private func applyImage() {
        needsDisplay = true
        let rotated = quarterTurns % 4 != 0 && image != nil
        rotatedImageLayer.isHidden = !rotated
        rotatedImageLayer.contents = rotated ? image : nil
        rotatedImageLayer.frame = bounds
        // SwiftUI's rotationEffect turns clockwise; Core Animation's positive angle is counterclockwise.
        rotatedImageLayer.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(quarterTurns) * .pi / 2))
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        let rotated = quarterTurns % 4 != 0
        layer.contents = rotated ? nil : image
        let gravity: CALayerContentsGravity = fillsFrame ? .resizeAspectFill : .resizeAspect
        layer.contentsGravity = gravity
        rotatedImageLayer.contentsGravity = gravity
        // Only behind the placeholder: a loaded image narrower than its frame, such as a RAW the
        // server reports without a resolution, is letterboxed on the browser's own background.
        layer.backgroundColor = image == nil ? resolved(NSColor.secondaryLabelColor.withAlphaComponent(0.08)) : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateAppearance()
    }

    private func updateAppearance() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for sublayer in [rotatedImageLayer, placeholderLayer, favoriteBadge, ratingBadge, ratingText, ratingHeart,
                         durationBadge, rawBadge, rawText, stackBadge, stackIcon, stackText] as [CALayer] {
            sublayer.contentsScale = scale
        }
        favoriteBadge.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        ratingBadge.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        durationBadge.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        rawBadge.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        stackBadge.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        stackSymbol = Self.symbol("square.stack.3d.up.fill", pointSize: 9, weight: .semibold, color: .white,
                                  appearance: effectiveAppearance, scale: scale)
        if let stackSymbol {
            stackIconSize = CGSize(width: CGFloat(stackSymbol.width) / scale, height: CGFloat(stackSymbol.height) / scale)
        }
        stackIcon.contents = stackSymbol
        durationBadge.foregroundColor = NSColor.white.cgColor
        heartSymbol = Self.symbol("heart.fill", pointSize: 10, weight: .semibold, color: .white,
                                  appearance: effectiveAppearance, scale: scale)
        stripedHeartSymbol = Self.stripedHeart(pointSize: 10, weight: .semibold, appearance: effectiveAppearance, scale: scale)
        ellipsisSymbol = Self.symbol("ellipsis", pointSize: 10, weight: .semibold, color: .white,
                                     appearance: effectiveAppearance, scale: scale)
        if let heartSymbol {
            heartSize = CGSize(width: CGFloat(heartSymbol.width) / scale, height: CGFloat(heartSymbol.height) / scale)
        }
        layoutBadges()
        updatePlaceholder()
        needsDisplay = true
    }

    private func updatePlaceholder() {
        let visible = image == nil
        placeholderLayer.isHidden = !visible
        guard visible else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let name = failed ? "photo.badge.exclamationmark" : "photo"
        let color: NSColor = failed ? .secondaryLabelColor : .tertiaryLabelColor
        let symbol = Self.symbol(name, pointSize: 13, weight: .regular, color: color,
                                 appearance: effectiveAppearance, scale: scale)
        placeholderLayer.contents = symbol
        let size = symbol.map { CGSize(width: CGFloat($0.width) / scale, height: CGFloat($0.height) / scale) } ?? .zero
        placeholderLayer.frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                        width: size.width, height: size.height)
    }

    private func updateStackBadge(_ count: Int) {
        guard count > 1 else { stackBadge.isHidden = true; return }
        let text = "\(count)"
        if (stackText.string as? NSAttributedString)?.string != text {
            stackText.string = NSAttributedString(string: text, attributes: [.font: Self.rawFont, .foregroundColor: NSColor.white])
            let size = (text as NSString).size(withAttributes: [.font: Self.rawFont])
            stackTextSize = CGSize(width: ceil(size.width), height: ceil(size.height))
        }
        stackBadge.isHidden = false
    }

    private func updateBadges(_ item: PhotoItem, favorite: BrowserFavoriteMark) {
        badgeFavorite = favorite
        badgeRating = item.rating
        rawBadge.isHidden = !item.isRAW
        if item.type == "video", let duration = item.additional?.videoMeta?.duration, duration.isFinite, duration > 0 {
            let text = ThumbnailBadgeOverlay.formattedDuration(duration)
            let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
            if durationBadge.string as? String != text {
                durationBadge.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            }
            let textSize = (text as NSString).size(withAttributes: [.font: font])
            durationBadge.bounds.size = CGSize(width: ceil(textSize.width) + 10, height: ceil(textSize.height) + 4)
            durationBadge.isHidden = false
        } else {
            durationBadge.isHidden = true
        }
        layoutBadges()
    }

    /// The part of the cell the image covers: the whole frame while loading or when filling, and
    /// the aspect-fitted image otherwise, so badges sit on the photo even when it is letterboxed.
    private var badgeArea: CGRect {
        guard let image, !fillsFrame, image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let turned = quarterTurns % 2 != 0
        let imageWidth = CGFloat(turned ? image.height : image.width)
        let imageHeight = CGFloat(turned ? image.width : image.height)
        let scale = min(bounds.width / imageWidth, bounds.height / imageHeight)
        let size = CGSize(width: imageWidth * scale, height: imageHeight * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height).integral
    }

    private static let badgeFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let rawFont = NSFont.systemFont(ofSize: 10, weight: .bold)
    private static let rawTextSize: CGSize = {
        let size = ("RAW" as NSString).size(withAttributes: [.font: rawFont])
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }()
    private static let badgeHeight: CGFloat = 19
    private static let textHeight = ceil(("★5" as NSString).size(withAttributes: [.font: badgeFont]).height)
    /// Widths of "★N" and "N", measured once: every rating badge shows one of these ten strings,
    /// so laying out badges after a resize only compares widths and moves layers.
    private static var textWidths: [String: CGFloat] = [:]
    private static func textWidth(_ text: String) -> CGFloat {
        if let width = textWidths[text] { return width }
        let width = ceil((text as NSString).size(withAttributes: [.font: badgeFont]).width)
        textWidths[text] = width
        return width
    }

    /// The heart and "★N" narrow step by step to fit the cell: separate badges, then one shared
    /// badge, then without the star. Where even that does not fit, an ellipsis says there is more
    /// rather than showing only part of it. The filmstrip's `ThumbnailBadgeOverlay` uses the same steps.
    private func layoutBadges() {
        let area = badgeArea
        if !durationBadge.isHidden {
            let size = durationBadge.bounds.size
            durationBadge.frame = CGRect(x: area.maxX - size.width - 5, y: area.minY + 5, width: size.width, height: size.height)
        }
        if !rawBadge.isHidden {
            let text = Self.rawTextSize, height = Self.badgeHeight
            rawBadge.frame = CGRect(x: area.minX + 5, y: area.maxY - 5 - height, width: text.width + 10, height: height)
            rawText.frame = CGRect(x: 5, y: (height - text.height) / 2, width: text.width, height: text.height)
        }
        if !stackBadge.isHidden {
            let icon = stackIconSize, text = stackTextSize, height = Self.badgeHeight
            let width = 5 + icon.width + 3 + text.width + 5
            stackBadge.frame = CGRect(x: area.maxX - 5 - width, y: area.maxY - 5 - height, width: width, height: height)
            stackIcon.frame = CGRect(x: 5, y: (height - icon.height) / 2, width: icon.width, height: icon.height)
            stackText.frame = CGRect(x: 5 + icon.width + 3, y: (height - text.height) / 2, width: text.width, height: text.height)
        }
        let favorite = badgeFavorite != .none, rating = badgeRating
        let heartSymbol = badgeFavorite == .some ? stripedHeartSymbol : heartSymbol
        ratingHeart.contents = heartSymbol
        let available = area.width - 10
        let starred = "★\(rating)", bare = "\(rating)"
        let shared = 5 + heartSize.width + 3 + 5
        if rating == 0 {
            showSymbolBadge(favorite ? heartSymbol : nil, at: area.origin)
        } else if !favorite {
            if Self.textWidth(starred) + 10 <= available {
                showSymbolBadge(nil, at: area.origin)
                showRatingBadge(starred, x: area.minX + 5, y: area.minY + 5, withHeart: false)
            } else if Self.textWidth(bare) + 10 <= available {
                showSymbolBadge(nil, at: area.origin)
                showRatingBadge(bare, x: area.minX + 5, y: area.minY + 5, withHeart: false)
            } else {
                showSymbolBadge(ellipsisSymbol, at: area.origin)
            }
        } else if 21 + 3 + Self.textWidth(starred) + 10 <= available {
            showSymbolBadge(heartSymbol, at: area.origin)
            showRatingBadge(starred, x: area.minX + 29, y: area.minY + 5, withHeart: false)
        } else if shared + Self.textWidth(starred) <= available {
            showSymbolBadge(nil, at: area.origin)
            showRatingBadge(starred, x: area.minX + 5, y: area.minY + 5, withHeart: true)
        } else if shared + Self.textWidth(bare) <= available {
            showSymbolBadge(nil, at: area.origin)
            showRatingBadge(bare, x: area.minX + 5, y: area.minY + 5, withHeart: true)
        } else {
            showSymbolBadge(ellipsisSymbol, at: area.origin)
        }
    }

    /// The single-symbol badge (heart or ellipsis) with the rating badge hidden, or neither for nil.
    private func showSymbolBadge(_ symbol: CGImage?, at origin: CGPoint) {
        ratingBadge.isHidden = true
        guard let symbol else { favoriteBadge.isHidden = true; return }
        favoriteBadge.contents = symbol
        favoriteBadge.frame = CGRect(x: origin.x + 5, y: origin.y + 5, width: 21, height: Self.badgeHeight)
        favoriteBadge.isHidden = false
    }

    /// The rating badge at `x`, with the heart inside it when the two share one badge.
    private func showRatingBadge(_ text: String, x: CGFloat, y: CGFloat, withHeart: Bool) {
        if (ratingText.string as? NSAttributedString)?.string != text {
            ratingText.string = NSAttributedString(string: text, attributes: [.font: Self.badgeFont, .foregroundColor: NSColor.white])
        }
        let textWidth = Self.textWidth(text)
        let textHeight = Self.textHeight
        let textX = withHeart ? 5 + heartSize.width + 3 : 5
        let height = Self.badgeHeight
        ratingBadge.frame = CGRect(x: x, y: y, width: textX + textWidth + 5, height: height)
        ratingText.frame = CGRect(x: textX, y: (height - textHeight) / 2, width: textWidth, height: textHeight)
        ratingHeart.isHidden = !withHeart
        if withHeart {
            ratingHeart.frame = CGRect(x: 5, y: (height - heartSize.height) / 2,
                                       width: heartSize.width, height: heartSize.height)
        }
        ratingBadge.isHidden = false
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotatedImageLayer.frame = bounds
        updatePlaceholder()
        layoutBadges()
        retryButton?.frame = CGRect(x: bounds.width - 32, y: bounds.height - 32, width: 28, height: 28)
        CATransaction.commit()
    }

    private func resolved(_ color: NSColor) -> CGColor {
        var cgColor = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { cgColor = color.cgColor }
        return cgColor
    }

    private static var symbolCache: [String: CGImage] = [:]

    /// A heart outline filled with diagonal stripes, for stacks with only some favorited files.
    private static func stripedHeart(pointSize: CGFloat, weight: NSFont.Weight, appearance: NSAppearance,
                                     scale: CGFloat) -> CGImage? {
        let key = "stripedHeart|\(pointSize)|\(weight.rawValue)|\(appearance.name.rawValue)|\(scale)"
        if let cached = symbolCache[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let filled = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration),
              let outline = NSImage(systemSymbolName: "heart", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) else { return nil }
        var result: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            let size = filled.size
            let image = NSImage(size: size, flipped: false) { rect in
                let stripes = NSBezierPath()
                var x = -rect.height
                while x < rect.width {
                    stripes.move(to: CGPoint(x: x, y: 0))
                    stripes.line(to: CGPoint(x: x + rect.height, y: rect.height))
                    x += 2.6
                }
                stripes.lineWidth = 1.1
                NSColor.black.setStroke()
                stripes.stroke()
                filled.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)
                outline.draw(in: rect)
                NSColor.white.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            var rect = CGRect(origin: .zero, size: size)
            result = image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
        }
        if let result { symbolCache[key] = result }
        return result
    }

    /// A tinted SF Symbol rendered once per appearance and scale.
    private static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor,
                               appearance: NSAppearance, scale: CGFloat) -> CGImage? {
        let key = "\(name)|\(pointSize)|\(weight.rawValue)|\(appearance.name.rawValue)|\(scale)|\(color.description)"
        if let cached = symbolCache[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        var result: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            let size = base.size
            let tinted = NSImage(size: size, flipped: false) { rect in
                base.draw(in: rect)
                color.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            var rect = CGRect(origin: .zero, size: size)
            result = tinted.cgImage(forProposedRect: &rect, context: nil,
                                    hints: [.ctm: AffineTransform(scale: scale)])
        }
        if let result { symbolCache[key] = result }
        return result
    }

    // MARK: Loading

    private func decodedKey(family: String, size: ThumbnailSize, repository: CachedPhotosRepository) -> String {
        "\(repository.namespace):\(family):\(size.rawValue):\(Self.maxPixel)"
    }

    private func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        endLoadInterval("ended")
    }

    private func endLoadInterval(_ outcome: StaticString) {
        guard let state = loadInterval else { return }
        loadInterval = nil
        SynologyDiagnostics.browserSignposts.endInterval("Thumbnail load", state, "\(outcome)")
    }

    /// Memory hits display synchronously; everything else reads, decodes and validates off
    /// the main thread and returns here only to show the decoded image.
    private func startLoad(_ content: BrowserPhotoCellContent, family: String) {
        cancelLoad()
        let generation = loadGeneration
        let signposter = SynologyDiagnostics.browserSignposts
        loadInterval = signposter.beginInterval("Thumbnail load", id: signposter.makeSignpostID())
        let identity = "\(family):\(content.size.rawValue)"
        let priorFailure = content.failures.contains(identity)
        failed = priorFailure
        setRetry(nil)
        let network = content.allowNetwork && !priorFailure
        let repository = content.repository
        if let hit = DecodedImages.shared.rendition(decodedKey(family: family, size: content.size, repository: repository)) {
            setImage(hit.cgImage, ns: hit.image)
            endLoadInterval("memory")
            if hit.verified || !network {
                updateRetry(content, identity: identity)
                return
            }
        }
        guard let descriptor = content.item.additional?.thumbnail else {
            failed = true
            endLoadInterval("ended")
            return
        }
        let size = content.size, collection = content.collection
        let keyPrefix = "\(repository.namespace):\(family)"
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Start to first repository result: repository actor wait plus "Cache lookup".
            var firstResult: OSSignpostIntervalState? = signposter.beginInterval("Thumbnail first result",
                                                                                 id: signposter.makeSignpostID())
            defer { if let firstResult { signposter.endInterval("Thumbnail first result", firstResult, "none") } }
            for await event in await repository.thumbnailWithFallback(descriptor, size: size,
                                                                      allowNetwork: network, collection: collection) {
                if let state = firstResult {
                    signposter.endInterval("Thumbnail first result", state)
                    firstResult = nil
                }
                guard !Task.isCancelled else { return }
                switch event {
                case .value(let value, let verified):
                    let key = "\(keyPrefix):\(value.size.rawValue):\(BrowserPhotoCellView.maxPixel)"
                    let rendition = await DecodedImages.shared.renditionImage(
                        key: key, data: value.data, verified: verified, maxPixel: BrowserPhotoCellView.maxPixel)
                    guard !Task.isCancelled else { return }
                    await self?.deliver(rendition, generation: generation)
                case .failure(let error):
                    await self?.deliverFailure(generation: generation, identity: identity, transient: error.isTransient)
                }
            }
        }
    }

    private func deliver(_ rendition: DecodedImages.Rendition?, generation: UInt64) {
        guard generation == loadGeneration else { return }
        guard let rendition else { failed = true; return }
        setImage(rendition.cgImage, ns: rendition.image)
        endLoadInterval("displayed")
    }

    private func deliverFailure(generation: UInt64, identity: String, transient: Bool) {
        guard generation == loadGeneration, let content else { return }
        failed = true
        content.failures.record(identity, transient: transient)
        updateRetry(content, identity: identity)
    }

    /// Loads a failed thumbnail again after the NAS answered again, unless its failure persists.
    func retryAfterConnectionRestored() {
        guard failed, let content, content.allowNetwork, let family = familyIdentity,
              !content.failures.contains("\(family):\(content.size.rawValue)") else { return }
        startLoad(content, family: family)
    }

    /// Mirrors the previous rule: a failed, network-eligible rendition offers a retry.
    private func updateRetry(_ content: BrowserPhotoCellContent, identity: String) {
        guard failed, content.allowNetwork, content.item.additional?.thumbnail?.isReady(content.size) == true else {
            setRetry(nil)
            return
        }
        setRetry { [weak self] in
            guard let self, let content = self.content, let family = self.familyIdentity else { return }
            content.failures.clear(identity)
            self.startLoad(content, family: family)
        }
    }

    /// Shows a retry control in the top trailing corner, or removes it.
    func setRetry(_ action: (() -> Void)?) {
        retryAction = action
        guard action != nil else {
            retryButton?.removeFromSuperview()
            retryButton = nil
            return
        }
        if retryButton == nil {
            let button = ThumbnailRetryControl()
            button.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            button.bezelStyle = .roundRect
            button.isBordered = true
            button.toolTip = "Retry thumbnail"
            button.setAccessibilityLabel("Retry thumbnail")
            button.target = self
            button.action = #selector(retry)
            addSubview(button)
            retryButton = button
        }
        retryButton?.frame = CGRect(x: bounds.width - 32, y: bounds.height - 32, width: 28, height: 28)
    }

    @objc private func retry() { retryAction?() }

    // MARK: Input, focus and accessibility

    /// Pointer input belongs to the document; only the retry control is hit-testable.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let retryButton, !isHidden else { return nil }
        let local = convert(point, from: superview)
        return retryButton.frame.contains(local) ? retryButton.hitTest(convert(local, to: retryButton.superview)) ?? retryButton : nil
    }

    override var acceptsFirstResponder: Bool { !isHidden }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { publishFocus() }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { publishFocus() }
        return result
    }

    private func publishFocus() {
        DispatchQueue.main.async { [weak self] in
            (self?.enclosingScrollView as? TimelineScrollView)?.publishFocusState()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onSelect?()
    }

    override func keyDown(with event: NSEvent) {
        let disallowed = event.modifierFlags.intersection([.command, .option, .control])
        if event.keyCode == 36, disallowed.isEmpty {
            onSelect?()
        } else if let command = event.browserSelectionCommand {
            onCommand?(command)
        } else {
            super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { !isHidden && itemID != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { accessibilityTitle }
    override func accessibilityValue() -> Any? { selected ? "selected" : "not selected" }
    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "Open") { [weak self] in
            guard let self else { return false }
            self.anchor.activate()
            return true
        }]
    }

    func activateViewerSource(_ anchor: PhotoViewerSourceAnchor) {
        onActivate?(anchor)
    }

    func viewerSourceAnchor(for itemID: Int64) -> PhotoViewerSourceAnchor? {
        !isHidden && anchor.itemID == itemID ? anchor : nil
    }

    override func resetCursorRects() {
        if !isHidden { addCursorRect(bounds, cursor: .pointingHand) }
    }
}
