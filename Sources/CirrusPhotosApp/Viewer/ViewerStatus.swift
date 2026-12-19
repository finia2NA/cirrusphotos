import Foundation
import PhotoCache
import SwiftUI
import SynologyAPI

/// The size of the image the viewer currently shows.
enum ViewerImageTier: Equatable, Sendable {
    case thumbnail(ThumbnailSize)
    case full

    var name: String {
        switch self {
        case .thumbnail(.sm): "Small"
        case .thumbnail(.m): "Medium"
        case .thumbnail(.xl): "Large"
        case .full: "Original"
        }
    }

    var description: String {
        switch self {
        case .thumbnail(.sm): "the small preview"
        case .thumbnail(.m): "the medium preview"
        case .thumbnail(.xl): "the large preview"
        case .full: "the original"
        }
    }
}

/// Playback state reported by the viewer's video player.
enum VideoPlaybackStatus: Equatable, Sendable {
    case loading
    case playing
    case paused
    case buffering
    /// Waiting for data, and none has arrived for `ViewerStatus.stallInterval`.
    case stalled
    case failed(String)
}

enum ViewerProgress: Equatable {
    case indeterminate
    case determinate(Double)
}

/// The viewer's status as "what's shown · what's happening", with a longer description for
/// hover and the progress bar's state. Progress is reported only for network work; cached
/// loads and local decoding finish too quickly to need it.
struct ViewerStatus: Equatable {
    var short: String
    var help: String
    var progress: ViewerProgress?
    /// The item is fully shown: full resolution, or video playing or paused.
    var isComplete = false

    /// How long a load may receive no data before it is reported as stalled.
    static let stallInterval: Duration = .seconds(8)
    /// The share of the progress bar given to the large preview when it loads alongside full
    /// resolution. Larger than its byte share, so its arrival is visible.
    static let largePreviewShare = 0.2

    static let opening = ViewerStatus(short: "Opening", help: "Opening the photo")

    static let signingInText = "Signing in to the NAS"

    static func message(_ text: String) -> ViewerStatus { ViewerStatus(short: text, help: text) }

    struct Video: Equatable {
        var variant: VideoPlaybackVariant
        var preference: VideoQualityPreference
        var playback: VideoPlaybackStatus?
    }

    struct Inputs: Equatable {
        var displayed: ViewerImageTier?
        var fullStatus: PhotoViewerResourceStatus
        var isLoadingLargePreview = false
        /// Large previews load before originals and are larger than the configured library rendition.
        var largePreviews = false
        var isDecoding = false
        var decodeFailure: String?
        var transfer: TransferProgress?
        /// Full-resolution bytes arrived from the NAS for this item, so decoding continues a
        /// network load.
        var networkLoaded = false
        var stalled = false
        var allowNetwork = true
        /// Requests wait while the app signs in to the NAS, at launch or after the session expired.
        var isSigningIn = false
        var video: Video?
        /// The item is a video whose playable rendition is not known yet or is unavailable.
        var isUnresolvedVideo = false
        /// Set when the original is not shown and the large preview is the best image.
        var fullImageLimit: FullImageLimit?
        /// RAW files follow the RAW quality setting.
        var isRAW = false
    }

    static func make(_ inputs: Inputs) -> ViewerStatus {
        let signingIn = inputs.isSigningIn && inputs.allowNetwork
        if let video = inputs.video { return make(video, signingIn: signingIn) }
        let shown = inputs.displayed
        func status(_ happening: String?, _ detail: String?, _ progress: ViewerProgress? = nil) -> ViewerStatus {
            let short = [shown?.name, happening].compactMap { $0 }.joined(separator: " · ")
            let showing = shown.map { "Showing \($0.description)" }
            let help = [showing, detail].compactMap { $0 }.joined(separator: "; ")
            return ViewerStatus(short: short.isEmpty ? "Loading" : short, help: capitalized(help), progress: progress)
        }
        if inputs.isUnresolvedVideo {
            if case .unsupported(let message) = inputs.fullStatus {
                return ViewerStatus(short: "Video unavailable", help: message, isComplete: true)
            }
            return status(signingIn ? signingInText : "Loading", "preparing the video")
        }
        if let failure = inputs.decodeFailure {
            return status("Original couldn't be decoded", failure)
        }
        if let limit = inputs.fullImageLimit {
            if inputs.isLoadingLargePreview && shown != .thumbnail(.xl) {
                if signingIn { return status(signingInText, "waiting to load the large preview") }
                return status("Loading", "loading the large preview")
            }
            return limited(limit, shown: shown, isRAW: inputs.isRAW)
        }
        // After a network load the bar stays full while decoding; a cached original decodes without it.
        let decoding = status("Decoding", "decoding the original", inputs.networkLoaded ? .determinate(1) : nil)
        if inputs.isDecoding { return decoding }
        switch inputs.fullStatus {
        case .ready(let verified, let validationFailure):
            guard shown == .full else { return decoding }
            let source: String
            if let validationFailure {
                source = "Showing the original from the cache; checking it against the NAS failed: \(validationFailure)"
            } else if verified {
                source = "Showing the original"
            } else {
                source = "Showing the original from the cache; not yet checked against the NAS"
            }
            return ViewerStatus(short: "Original", help: source, isComplete: true)
        case .loading:
            let what = inputs.isLoadingLargePreview ? "the large preview and the original" : "the original"
            // With large previews, the bar covers both: the preview's arrival fills the first
            // `largePreviewShare`, and full resolution the rest. Without one, full resolution is all of it.
            let hasPreview = shown == .thumbnail(.xl)
            let previewCounts = inputs.largePreviews && (hasPreview || inputs.isLoadingLargePreview)
            let previewPart = previewCounts && hasPreview ? largePreviewShare : 0
            let fullShare = previewCounts ? 1 - largePreviewShare : 1
            // Bytes reach the progress stream only from the NAS, so their arrival marks network work.
            let networkBytes = inputs.transfer.map { $0.completedBytes > 0 } ?? false
            let fullFraction = networkBytes ? inputs.transfer?.fractionCompleted : nil
            let combined = fullFraction.map { previewPart + fullShare * $0 }
            let reached = networkBytes ? (combined ?? (previewPart > 0 ? previewPart : nil)).map(ViewerProgress.determinate) : nil
            if signingIn && !networkBytes {
                return status(signingInText, "waiting to load \(what)")
            }
            if inputs.stalled {
                let seconds = Int(stallInterval.components.seconds)
                return status("Stalled", "loading \(what), but no data has arrived for \(seconds) seconds", reached)
            }
            guard let transfer = inputs.transfer, networkBytes else {
                return status("Loading", "loading \(what)")
            }
            let received = transfer.completedBytes.fileSizeText
            if let combined, let total = transfer.totalBytes {
                let percent = Int((combined * 100).rounded(.down))
                return status("Loading \(percent)%", "loading \(what): \(received) of \(total.fileSizeText)",
                              .determinate(combined))
            }
            return status("Loading", "loading \(what): \(received) received", reached ?? .indeterminate)
        case .idle:
            return status("Waiting", "waiting to load the original")
        case .failure(let message):
            let unavailable = inputs.allowNetwork ? "Original unavailable" : "Original unavailable offline"
            return status(unavailable, message)
        case .unsupported(let message):
            return status(shown == nil ? "Unavailable" : nil, message)
        }
    }

    /// The large preview (or, without one, the shown preview) is all there is: the status names
    /// a permission limit, and the hover says why. The Large quality setting adds no label.
    private static func limited(_ limit: FullImageLimit, shown: ViewerImageTier?, isRAW: Bool) -> ViewerStatus {
        let showing = "Showing \(shown?.description ?? "the preview")"
        let short: String?, reason: String
        switch limit {
        case .qualitySetting:
            short = nil
            reason = "\(isRAW ? "RAW" : "photo") quality is set to Large in Settings"
        case .viewOnly:
            short = "Max permitted resolution"
            reason = "your access only allows viewing, so the original isn't available. The owner can allow downloads to show it"
        case .refused:
            short = "Max permitted resolution"
            reason = "the NAS doesn't provide the original of this photo"
        case .sharedAlbum:
            short = "Max available resolution"
            reason = "originals aren't available in albums shared with you"
        }
        let line = [shown?.name, short].compactMap { $0 }.joined(separator: " · ")
        return ViewerStatus(short: line.isEmpty ? "Loading" : line,
                            help: "\(showing); \(reason).", isComplete: true)
    }

    private static func make(_ video: Video, signingIn: Bool) -> ViewerStatus {
        let name = video.variant.displayName
        var notes: [String] = []
        let fallbackNote: String?
        switch video.variant {
        case .converted(let chosen):
            notes.append("Playing the NAS-converted \(chosen.displayName) version")
            if let target = video.preference.targetQuality, chosen != target {
                fallbackNote = "\(target.displayName) unavailable"
                notes.append("\(target.displayName) has not been converted on the NAS")
            } else {
                fallbackNote = nil
            }
        case .original:
            notes.append("Playing the original file")
            if video.preference != .original {
                fallbackNote = "No converted quality available"
                notes.append("the NAS has no converted version")
            } else {
                fallbackNote = nil
            }
        }
        let happening: String?
        let progress: ViewerProgress?
        switch video.playback {
        case nil where signingIn, .loading where signingIn, .buffering where signingIn, .stalled where signingIn:
            happening = signingInText; progress = nil
            notes.append("waiting to load the video")
        case nil, .loading:
            happening = "Loading"; progress = .indeterminate
            notes.append("loading the video")
        case .buffering:
            happening = "Buffering"; progress = .indeterminate
            notes.append("waiting for more of the video to load")
        case .stalled:
            happening = "Stalled"; progress = nil
            notes.append("no video data has arrived for \(Int(stallInterval.components.seconds)) seconds")
        case .failed(let message):
            happening = "Can't play"; progress = nil
            notes.append(message)
        case .playing, .paused:
            happening = fallbackNote; progress = nil
        }
        let short = [name, happening].compactMap { $0 }.joined(separator: " · ")
        let complete = video.playback == .playing || video.playback == .paused
        return ViewerStatus(short: short, help: capitalized(notes.joined(separator: "; ")), progress: progress,
                            isComplete: complete)
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// What the progress bar shows.
enum ViewerBarState: Equatable {
    case hidden
    case progress(ViewerProgress)
    /// A visible load finished: a full green bar, briefly.
    case completed
}

/// Holds the viewer's status apart from the presentation so frequent progress updates only
/// redraw the title and progress bar. It also decides what the bar shows: indeterminate progress
/// appears only after `indeterminateDelay`, so quick cached work never flashes a bar, and a load
/// whose bar was visible ends with a green bar for `completionDuration`.
@MainActor
final class ViewerStatusModel: ObservableObject {
    @Published private(set) var status: ViewerStatus = .opening
    @Published private(set) var bar: ViewerBarState = .hidden

    static let indeterminateDelay: Duration = .milliseconds(500)
    static let completionDuration: Duration = .milliseconds(500)

    private var generation: UInt64?
    private var pendingIndeterminate: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?

    /// `generation` identifies the shown item; a new item never inherits the previous bar.
    func update(_ next: ViewerStatus, generation: UInt64?) {
        if status != next { status = next }
        if generation != self.generation {
            self.generation = generation
            cancelPending()
            completionTask?.cancel()
            completionTask = nil
            setBar(.hidden)
        }
        if bar == .completed { return }
        if next.isComplete {
            cancelPending()
            if case .progress = bar { complete() }
            return
        }
        switch next.progress {
        case .determinate(let fraction):
            cancelPending()
            setBar(.progress(.determinate(fraction)))
        case .indeterminate:
            if case .progress = bar { setBar(.progress(.indeterminate)); return }
            guard pendingIndeterminate == nil else { return }
            pendingIndeterminate = Task { [weak self] in
                do { try await Task.sleep(for: Self.indeterminateDelay) } catch { return }
                guard let self, self.generation == generation, self.status.progress == .indeterminate else { return }
                self.pendingIndeterminate = nil
                self.setBar(.progress(.indeterminate))
            }
        case nil:
            cancelPending()
            setBar(.hidden)
        }
    }

    private func complete() {
        setBar(.completed)
        completionTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.completionDuration) } catch { return }
            guard let self, self.bar == .completed else { return }
            self.completionTask = nil
            self.setBar(.hidden)
        }
    }

    private func cancelPending() {
        pendingIndeterminate?.cancel()
        pendingIndeterminate = nil
    }

    private func setBar(_ next: ViewerBarState) {
        if bar != next { bar = next }
    }
}

/// A thin bar under the viewer status in the toolbar title. It keeps its space when idle, so
/// the title does not move.
struct ViewerProgressBar: View {
    @ObservedObject var model: ViewerStatusModel
    let reduceMotion: Bool

    /// Opaque: the accent color at full strength at the leading head, blended toward the window
    /// background (not made transparent) along the tail.
    private var fill: LinearGradient {
        let tail = Color.accentColor.mix(with: Color(nsColor: .windowBackgroundColor), by: 0.6)
        let middle = Color.accentColor.mix(with: Color(nsColor: .windowBackgroundColor), by: 0.35)
        return LinearGradient(stops: [.init(color: tail, location: 0),
                                      .init(color: middle, location: 0.6),
                                      .init(color: .accentColor, location: 1)],
                              startPoint: .leading, endPoint: .trailing)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                switch model.bar {
                case .progress(.determinate(let fraction)):
                    Capsule()
                        .fill(fill)
                        .frame(width: max(3, geometry.size.width * fraction))
                        .animation(.easeOut(duration: 0.2), value: fraction)
                case .progress(.indeterminate):
                    if reduceMotion {
                        Capsule().fill(Color.accentColor.mix(with: Color(nsColor: .windowBackgroundColor), by: 0.35))
                    } else {
                        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                            let period = 1.4
                            let phase = context.date.timeIntervalSinceReferenceDate
                                .truncatingRemainder(dividingBy: period) / period
                            let width = geometry.size.width * 0.3
                            Capsule()
                                .fill(fill)
                                .frame(width: width)
                                .offset(x: (geometry.size.width + width) * phase - width)
                        }
                    }
                case .completed:
                    Capsule().fill(Color.green)
                case .hidden:
                    EmptyView()
                }
            }
            .clipShape(Capsule())
            .opacity(model.bar == .hidden ? 0 : 1)
            .animation(.easeOut(duration: 0.25), value: model.bar == .hidden)
        }
        .frame(height: 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
