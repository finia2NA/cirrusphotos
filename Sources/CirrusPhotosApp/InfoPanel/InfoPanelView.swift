import AppKit
import SwiftUI

enum InfoPanelScene {
    static let id = "photo-info"
}

struct InfoPanelView: View {
    @EnvironmentObject private var infoPanel: InfoPanelModel
    @Environment(LibraryModel.self) private var model

    var body: some View {
        content
            .padding(14)
            .frame(width: 280, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(InfoPanelWindowConfigurator())
            .onAppear { infoPanel.setVisible(true) }
            .onDisappear { infoPanel.setVisible(false) }
    }

    @ViewBuilder
    private var content: some View {
        switch infoPanel.content.kind {
        case .empty:
            Text("Select photos to view info.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 80)
                .accessibilityLabel("Info")
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Info unavailable")
        case .multiple:
            multipleContent
        case .single:
            singleContent
        }
    }

    private var multipleContent: some View {
        let content = infoPanel.content
        return VStack(alignment: .leading, spacing: 6) {
            Text(content.countText)
                .font(.title3.weight(.semibold))
            if !content.dateRangeText.isEmpty {
                Text(content.dateRangeText)
                    .foregroundStyle(.secondary)
            }
            sizeRow(content)
            if !content.pins.isEmpty {
                InfoPanelMapView(pins: content.pins)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(multipleAccessibilityLabel(content))
    }

    @ViewBuilder
    private func sizeRow(_ content: InfoPanelContent) -> some View {
        HStack(spacing: 6) {
            if content.isResolvingSize {
                ProgressView()
                    .controlSize(.small)
            } else if let sizeText = content.sizeText {
                Text(sizeText)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private var singleContent: some View {
        let content = infoPanel.content
        return VStack(alignment: .leading, spacing: 8) {
            if let filename = content.filename {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: content.mediaKind?.systemImage ?? "doc")
                            .accessibilityHidden(true)
                        copyButton(label: filename, value: filename, help: "Copy filename")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(content.mediaKind?.accessibilityLabel ?? "File"), \(filename)")
                    Spacer(minLength: 6)
                    if !content.isLoading { favoriteButton(content) }
                }
                .font(.headline)
            }
            if content.itemIDText != nil || content.folderPath != nil {
                HStack(spacing: 4) {
                    if let itemID = content.itemIDText {
                        copyButton(label: "ID \(itemID)", value: itemID, help: "Copy item ID")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if content.itemIDText != nil, content.folderPath != nil {
                        Text("·")
                    }
                    if let folderPath = content.folderPath {
                        copyButton(label: folderPath, value: folderPath, help: "Copy Synology path")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            if content.isLoading {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading info…")
                        .foregroundStyle(.secondary)
                }
            } else {
                if let dateTimeText = content.dateTimeText {
                    Text(dateTimeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ratingRow(content)
                if !content.tags.isEmpty {
                    TagFlowLayout(spacing: 4) {
                        ForEach(content.tags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary))
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Tags, \(content.tags.joined(separator: ", "))")
                }
                Divider()
                if let camera = content.camera {
                    Text(camera)
                }
                if let lens = content.lens {
                    Text(lens)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                metricsRow(content)
                if !content.stackFiles.isEmpty {
                    Divider()
                    Label("Stacked with", systemImage: "square.stack.3d.up")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(content.stackFiles, id: \.self) { file in
                        Text(file)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if !content.exposure.isEmpty {
                    Divider()
                    Text(content.exposure.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if content.place != nil || !content.pins.isEmpty {
                    Divider()
                }
                if let place = content.place {
                    Button {
                        model.openPlace(place.id, space: place.space)
                    } label: {
                        Label(place.name, systemImage: "mappin.and.ellipse")
                            .font(.callout)
                            .lineLimit(2)
                            .foregroundStyle(.tint)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show photos from this place")
                    .accessibilityLabel("Show photos from \(place.name)")
                }
                if !content.pins.isEmpty {
                    InfoPanelMapView(pins: content.pins)
                }
            }
        }
    }

    private func favoriteButton(_ content: InfoPanelContent) -> some View {
        let canFavorite = model.canFavoriteFromInfoPanel(viewerActive: infoPanel.isViewerActive,
                                                         collection: infoPanel.currentBrowserCollection,
                                                         selection: infoPanel.currentBrowserSelection)
        return Button {
            model.toggleInfoPanelFavorite(viewerActive: infoPanel.isViewerActive,
                                          collection: infoPanel.currentBrowserCollection,
                                          selection: infoPanel.currentBrowserSelection)
        } label: {
            Image(systemName: content.isFavorite ? "heart.fill" : "heart")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(!canFavorite)
        .help(content.isFavorite ? "Remove from Favorites" : "Add to Favorites")
        .accessibilityLabel(content.isFavorite ? "Remove from Favorites" : "Add to Favorites")
    }

    private func ratingRow(_ content: InfoPanelContent) -> some View {
        let canRate = model.canRateFromInfoPanel(viewerActive: infoPanel.isViewerActive,
                                                 collection: infoPanel.currentBrowserCollection,
                                                 selection: infoPanel.currentBrowserSelection)
        return HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    // Clicking the current rating's star clears it.
                    model.setInfoPanelRating(star == content.rating ? 0 : star,
                                             viewerActive: infoPanel.isViewerActive,
                                             collection: infoPanel.currentBrowserCollection,
                                             selection: infoPanel.currentBrowserSelection)
                } label: {
                    Image(systemName: "star.fill")
                        .foregroundStyle(star <= content.rating ? AnyShapeStyle(.orange) : AnyShapeStyle(.quaternary))
                }
                .buttonStyle(.plain)
                .disabled(!canRate)
                .accessibilityLabel("\(star) \(star == 1 ? "star" : "stars")")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rating, \(content.rating) of 5 stars")
    }

    private func copyButton(label: String, value: String, help: String) -> some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
        } label: {
            Text(label)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func metricsRow(_ content: InfoPanelContent) -> some View {
        var parts: [String] = []
        if let durationText = content.durationText { parts.append(durationText) }
        parts.append(contentsOf: content.metrics)
        return HStack(spacing: 8) {
            if !parts.isEmpty {
                Text(parts.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let formatBadge = content.formatBadge {
                Text(formatBadge)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.quaternary))
            }
        }
    }

    private func multipleAccessibilityLabel(_ content: InfoPanelContent) -> String {
        var parts = ["Info", content.countText]
        if !content.dateRangeText.isEmpty { parts.append(content.dateRangeText) }
        if let sizeText = content.sizeText { parts.append(sizeText) }
        return parts.joined(separator: ", ")
    }

}

/// Wraps tag chips onto as many lines as the width needs.
private struct TagFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (subview, origin) in zip(subviews, result.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (origins, CGSize(width: maxX, height: y + rowHeight))
    }
}

struct InfoPanelWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowConfiguratorView {
        WindowConfiguratorView()
    }

    func updateNSView(_ nsView: WindowConfiguratorView, context: Context) {}

    final class WindowConfiguratorView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            configure()
            DispatchQueue.main.async { [weak self] in self?.configure() }
        }

        private func configure() {
            guard let window else { return }
            window.collectionBehavior.formUnion([.transient, .ignoresCycle, .fullScreenAuxiliary])
            window.styleMask.remove(.resizable)
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        }
    }
}
