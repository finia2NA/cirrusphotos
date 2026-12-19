import AppKit
import PhotoCache
import SwiftUI
import SynologyAPI
import TimelineCore

struct PhotoViewerView: View {
    @Environment(LibraryModel.self) private var library
    @ObservedObject var viewer: PhotoViewerPresentation
    var pinnedAlbumIDs: [Int64] = []
    let toolbarInset: CGFloat
    let reduceMotion: Bool
    let pixelInterpolation: PixelInterpolationPreference
    let videoMuted: Bool
    let showsFilmstrip: Bool
    let cropsThumbnailsToSquare: Bool
    let showsHistogram: Bool
    let showsHighlightPeaking: Bool
    let showsFocusEdges: Bool
    @AppStorage(AppPreferences.Key.viewerHighlightThreshold) private var highlightThreshold = 100.0
    @AppStorage(AppPreferences.Key.viewerFocusEdgeTolerance) private var focusEdgeTolerance = 1.5
    @State private var inspectionOverlay: CGImage?
    @State private var inspectionGeneration: UInt64?
    @State private var focusOverlay: CGImage?
    @State private var focusGeneration: UInt64?
    @State private var histogramOpacity: CGFloat = 1
    @State private var filmstripHeight: CGFloat = 100
    let onVideoMuteChanged: (Bool) -> Void
    let onSelectionChanged: (PhotoViewerState) -> Void
    let onClose: () -> Void
    let onInteractiveDismiss: () -> Void

    var body: some View {
        GeometryReader { geometry in
        VStack(spacing: 0) {
        ZStack {
            PhotoViewerCanvas(image: viewer.image,
                              selectionGeneration: viewer.state?.selection.generation ?? 1,
                              inspectionOverlay: showsHighlightPeaking && viewer.state?.item?.isVideo != true &&
                                viewer.state?.selection.generation == inspectionGeneration ? inspectionOverlay : nil,
                              focusOverlay: showsFocusEdges && viewer.state?.item?.isVideo != true &&
                                viewer.state?.selection.generation == focusGeneration ? focusOverlay : nil,
                              zoom: viewer.zoom,
                              toolbarInset: toolbarInset,
                              openingSourceRect: viewer.source.rectInWindowContent(),
                              reduceMotion: reduceMotion,
                              interactiveDismissalEnabled: !reduceMotion,
                              interactivePagingEnabled: !reduceMotion,
                              previousImage: viewer.previousNeighborImage,
                              nextImage: viewer.nextNeighborImage,
                              previousItemID: viewer.previousNeighborItemID,
                              nextItemID: viewer.nextNeighborItemID,
                              previousIsLivePhoto: viewer.previousNeighborIsLivePhoto,
                              nextIsLivePhoto: viewer.nextNeighborIsLivePhoto,
                              interpolation: pixelInterpolation.imageInterpolation(
                                isFullResolution: viewer.isDisplayingFullResolution
                              ),
                              pagingInterpolation: pixelInterpolation.imageInterpolation(
                                isFullResolution: false
                              ),
                              videoConfiguration: viewer.state.flatMap { state in
                                state.videoResource.map { resource in
                                    VideoConfiguration(repository: viewer.repository, resource: resource,
                                                       generation: state.selection.generation,
                                                       allowNetwork: state.allowNetwork && state.metadataVerified,
                                                       poster: viewer.image, isMuted: videoMuted,
                                                       onMuteChanged: onVideoMuteChanged,
                                                       onPlaybackStatus: { [generation = state.selection.generation] status in
                                                           viewer.noteVideoPlayback(status, generation: generation)
                                                       })
                                }
                              },
                              livePhotoConfiguration: viewer.state.flatMap { state in
                                guard let item = state.item, item.mediaKind == .livePhoto,
                                      state.metadataVerified, state.allowNetwork,
                                      viewer.isDisplayingBestStill,
                                      item.additional?.orientation == item.additional?.orientationOriginal else { return nil }
                                return LivePhotoConfiguration(repository: viewer.repository, itemID: item.id, collection: viewer.collection,
                                                              generation: state.selection.generation, isMuted: videoMuted)
                              },
                              showsLivePhotoIndicator: viewer.state?.item?.mediaKind == .livePhoto,
                              controller: viewer.canvasController,
                              onPrevious: viewer.navigatePrevious,
                              onNext: viewer.navigateNext,
                              onClose: onClose,
                              onInteractiveDismiss: onInteractiveDismiss,
                              onBackdropOpacityChanged: { opacity, duration in
                                DispatchQueue.main.async {
                                    if duration > 0 { withAnimation(.easeInOut(duration: duration)) { histogramOpacity = opacity } }
                                    else { histogramOpacity = opacity }
                                }
                              }, downloadMenu: {
                                guard let state = viewer.state, state.metadataVerified, state.allowNetwork,
                                      let item = state.item else { return nil }
                                let repository = viewer.repository
                                let stackFileExtensions = library.stackSummaries(for: viewer.collection)[item.id]?.fileExtensions ?? []
                                let fileKinds = PhotoFileKind.offered(stacks: [stackFileExtensions]).map(\.kind)
                                let menu = item.hasDisplayableStillImage && library.capabilities(for: viewer.collection).allowsDownloads ? photoDownloadMenu(fileKinds: fileKinds) { kind, choose, files in
                                    library.downloadViewerItem(item, repository: repository, collection: viewer.collection, kind: kind,
                                                               choose: choose, files: files)
                                } : NSMenu()
                                if library.capabilities(for: viewer.collection).allowsPersonalActions && item.hasDisplayableStillImage {
                                    addEditMenu(to: menu, filename: item.filename, stackFileExtensions: stackFileExtensions) { application, files in
                                        library.editViewerItem(item, repository: repository, collection: viewer.collection,
                                                               application: application, files: files)
                                    }
                                }
                                if let captured = library.viewerAlbumSnapshot(collection: viewer.collection, fingerprint: viewer.index.fingerprint,
                                                                              ordinal: state.desiredLocation.ordinal, itemID: item.id) {
                                    library.addAlbumMembershipMenu(to: menu, captured: captured, pinnedIDs: pinnedAlbumIDs)
                                }
                                if library.capabilities(for: viewer.collection).allowsSpaceItemActions, viewer.canAnnotate {
                                    library.addAnnotationMenus(to: menu, target: library.viewerAnnotationTarget(viewer),
                                        favorite: library.canToggleViewerFavorite
                                            ? .init(favorited: viewer.state?.item.map { library.favoriteMark($0, in: viewer.collection) } == .all, toggle: { library.toggleViewerFavorite() }) : nil)
                                }
                                return menu.items.isEmpty ? nil : menu
                              }, startFileDrag: { view, event in
                                guard !viewer.isIncoming, let state = viewer.state, state.metadataVerified, state.allowNetwork,
                                      let item = state.item, item.hasDisplayableStillImage,
                                      item.filename?.isEmpty == false else { return false }
                                let stacks = library.stackFiles(for: viewer.collection)
                                let delivery = PhotoDragPayload.files(for: [item], stacks: stacks)
                                    .map { PhotoDragPayload.Delivery.files($0) } ?? .folder(name: "Photos")
                                let payload = PhotoDragPayload(repository: viewer.repository, source: .item(item, collection: viewer.collection),
                                                               count: 1 + stacks.hidden(behind: item.id).count, delivery: delivery)
                                let preview = state.thumbnailData.flatMap { NSImage(data: $0) } ?? viewer.source.image ?? viewer.image
                                let local = library.viewerAlbumSnapshot(collection: viewer.collection, fingerprint: viewer.index.fingerprint,
                                                                        ordinal: state.desiredLocation.ordinal, itemID: item.id)
                                    .flatMap { captured in captured.captureSelection(timeline: captured.timeline).map {
                                        SelectionDragRegistry.Entry(selection: $0, sourceAlbumID: captured.sourceAlbumID, namespace: viewer.repository.namespace,
                                                                    fileCount: library.fileCount(of: $0))
                                    } }
                                return PhotoFileDragSource.begin(session: library.session, payload: payload, previews: [preview].compactMap { $0 },
                                                                 cropsToSquare: cropsThumbnailsToSquare,
                                                                 from: view, event: event, localSelection: local,
                                                                 text: SelectionText.csv(for: [item], stacks: stacks))
                              }) { viewer.zoom = Double($0) }
                .accessibilityLabel(viewer.filename)

            if viewer.image == nil, viewer.state?.item?.isVideo != true,
               viewer.invalidationMessage == nil {
                let lines = [viewer.metadataFailure].compactMap { $0 } + viewer.problems
                if !viewer.hasFinishedWithoutImage || !lines.isEmpty {
                    VStack(spacing: 10) {
                        if !viewer.hasFinishedWithoutImage { ProgressView(viewer.isSigningIn ? "\(ViewerStatus.signingInText)…" : "Loading preview…") }
                        ViewerProblemList(problems: lines)
                    }
                    .viewerMessageBox()
                }
            }

            if let message = viewer.unavailableVideoMessage {
                VStack(spacing: 8) {
                    Image(systemName: "video.slash")
                    Text(message)
                }
                .font(.callout)
                .viewerMessageBox()
            } else if let message = viewer.invalidationMessage {
                Label(message, systemImage: "arrow.clockwise")
                    .font(.callout)
                    .viewerMessageBox()
            } else if viewer.state?.item?.isVideo == true {
                // Above the video, clear of the playback controls.
                if !viewer.problems.isEmpty {
                    ViewerProblemList(problems: viewer.problems)
                        .viewerMessageBox(padding: 12)
                        .padding(.top, toolbarInset + 12)
                        .padding(.horizontal, 24)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            } else {
                VStack(spacing: 12) {
                    if viewer.image != nil, !viewer.problems.isEmpty {
                        ViewerProblemList(problems: viewer.problems)
                            .viewerMessageBox(padding: 12)
                    }
                    if viewer.canRetry {
                        Button("Retry Original") { viewer.retry() }
                            .buttonStyle(.glass)
                    }
                }
                .padding(.bottom, 24)
                .padding(.horizontal, 24)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showsHistogram, viewer.state?.item?.isVideo != true, let image = viewer.image {
                ViewerHistogram(image: image)
                    .padding(.top, toolbarInset + 12)
                    .padding([.leading, .trailing, .bottom], 12)
                    .opacity(histogramOpacity)
            }
        }
        .frame(height: max(0, geometry.size.height - (showsFilmstrip ? filmstripHeight + 10 : 0)))
        if showsFilmstrip {
            FilmstripDivider(height: $filmstripHeight)
                .frame(height: 10)
                .background(Color(nsColor: .windowBackgroundColor))
                .accessibilityLabel("Filmstrip height")
                .accessibilityValue("\(Int(filmstripHeight)) points")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: filmstripHeight = min(220, filmstripHeight + 10)
                    case .decrement: filmstripHeight = max(56, filmstripHeight - 10)
                    @unknown default: break
                    }
                }
            ViewerFilmstrip(viewer: viewer, height: filmstripHeight,
                            cropsToSquare: cropsThumbnailsToSquare)
                .frame(height: filmstripHeight)
        }
        }
        }
        .task(id: InspectionRequest(image: viewer.image.map(ObjectIdentifier.init),
                                    generation: viewer.state?.selection.generation,
                                    enabled: showsHighlightPeaking && viewer.state?.item?.isVideo != true,
                                    threshold: highlightThreshold)) {
            guard showsHighlightPeaking, viewer.state?.item?.isVideo != true,
                  let generation = viewer.state?.selection.generation,
                  let source = viewer.image,
                  let image = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let result = await ViewerInspectionEngine.shared.overlay(for: image, module: .highlightPeaking(threshold: highlightThreshold))
            guard !Task.isCancelled, let result, viewer.state?.selection.generation == generation else { return }
            inspectionGeneration = generation
            inspectionOverlay = result
        }
        .task(id: FocusEdgeRequest(image: viewer.image.map(ObjectIdentifier.init),
                                   generation: viewer.state?.selection.generation,
                                   enabled: showsFocusEdges && viewer.state?.item?.isVideo != true,
                                   tolerance: focusEdgeTolerance)) {
            guard showsFocusEdges, viewer.state?.item?.isVideo != true,
                  let generation = viewer.state?.selection.generation,
                  let source = viewer.image,
                  let image = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let result = await ViewerInspectionEngine.shared.overlay(for: image, module: .focusEdges(widthTolerance: focusEdgeTolerance))
            guard !Task.isCancelled, let result, viewer.state?.selection.generation == generation else { return }
            focusGeneration = generation
            focusOverlay = result
        }
        .onAppear {
            viewer.setFilmstripEnabled(showsFilmstrip)
            if let state = viewer.state { onSelectionChanged(state) }
        }
        .onChange(of: showsFilmstrip) { _, enabled in viewer.setFilmstripEnabled(enabled) }
        .onChange(of: viewer.state?.selection) { _, _ in
            if let state = viewer.state { onSelectionChanged(state) }
        }
        .onChange(of: viewer.canToggleFavorite) { _, _ in
            if let state = viewer.state { onSelectionChanged(state) }
        }
    }
}

private struct FocusEdgeRequest: Equatable {
    let image: ObjectIdentifier?
    let generation: UInt64?
    let enabled: Bool
    let tolerance: Double
}

private struct InspectionRequest: Equatable {
    let image: ObjectIdentifier?
    let generation: UInt64?
    let enabled: Bool
    let threshold: Double
}

/// One line per problem with the shown photo.
private struct ViewerProblemList: View {
    let problems: [String]

    var body: some View {
        if !problems.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
        }
    }
}

private extension View {
    /// A glass box that hugs its message up to a maximum width. Clicks and trackpad gestures
    /// over it reach the canvas behind it.
    func viewerMessageBox(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .glassEffect(.regular, in: .rect(cornerRadius: padding))
            .frame(maxWidth: 480 + 2 * padding)
            .allowsHitTesting(false)
    }
}
