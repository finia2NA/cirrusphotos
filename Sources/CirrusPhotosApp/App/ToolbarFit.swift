import AppKit
import SwiftUI

/// Decides which toolbar items the app hides in its own More menu when the window is too narrow.
///
/// AppKit's overflow menu collapses every flexible space once one item overflows, which leaves the
/// trailing items stranded next to the title. The toolbar therefore never overflows: the shell
/// hides or narrows the items that do not fit and offers hidden ones in a More menu.
enum ToolbarFit {
    /// Room kept free beyond the item widths, so that AppKit itself never overflows. AppKit needs up
    /// to 28 points for the gaps between groups and around the title, however many items there are.
    static let margin: CGFloat = 40
    static let moreID = "more"

    /// One way to make room: hide an item, or show a narrower `replacement` in its place.
    struct Step: Equatable {
        var item: String
        var replacement: String?
    }

    /// How many of `steps`, taken in order, make the items fit in `available` points.
    /// - Parameters:
    ///   - kept: Items that are always shown, such as Back and Activity.
    ///   - steps: The steps to take, the first one first. An item that only appears as an earlier
    ///     step's replacement starts out hidden.
    ///   - widths: Measured or estimated item widths, including the More button.
    static func stepCount(kept: [String], steps: [Step], widths: [String: CGFloat],
                          available: CGFloat) -> Int {
        let replacements = Set(steps.compactMap(\.replacement))
        var shown = kept + steps.map(\.item).filter { !replacements.contains($0) }
        func fits() -> Bool {
            shown.reduce(margin) { $0 + (widths[$1] ?? 0) } <= available
        }
        if fits() { return 0 }
        for (index, step) in steps.enumerated() {
            shown.removeAll { $0 == step.item }
            if let replacement = step.replacement {
                shown.append(replacement)
            } else if !shown.contains(moreID) {
                // The first item to leave brings the More button.
                shown.append(moreID)
            }
            if fits() { return index + 1 }
        }
        return steps.count
    }
}

/// The room the toolbar's items have, and the widths of the items as last shown.
struct ToolbarFitMetrics: Equatable {
    var available: CGFloat = .greatestFiniteMagnitude
    var widths: [String: CGFloat] = [:]
}

/// The latest metrics, kept out of SwiftUI's state: the room changes with every step of a window
/// resize, and the toolbar redraws only when that changes which items fit.
@MainActor
final class ToolbarFitMetricsStore {
    var metrics = ToolbarFitMetrics()
}

/// Measures the window's toolbar: the width between the sidebar and the window's trailing edge, and
/// the width of every visible item. Hidden and collapsed items keep the width they last had while
/// shown.
struct ToolbarFitReader: NSViewRepresentable {
    /// Items shown smaller than their content, whose measured width would not be their own.
    let collapsedIDs: Set<String>
    /// The key an item's width is stored under, when its width depends on what it shows.
    var widthKeys: [String: String] = [:]
    /// A value the owner reads in its body and changes when the items that fit change. The reader
    /// measures again after every redraw.
    let revision: Int
    let onChange: (ToolbarFitMetrics) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView() }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.collapsedIDs = collapsedIDs
        view.widthKeys = widthKeys
        view.onChange = onChange
        view.measureSoon()
    }

    final class ReaderView: NSView {
        var collapsedIDs: Set<String> = []
        var widthKeys: [String: String] = [:]
        var onChange: ((ToolbarFitMetrics) -> Void)?
        private var metrics = ToolbarFitMetrics()
        private var observers: [NSObjectProtocol] = []
        private var itemObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
        /// Item views whose width changes are observed.
        private let observedViews = NSHashTable<NSView>.weakObjects()
        private var pending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
            observedViews.removeAllObjects()
            itemObservations = [:]
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification,
                         NSWindow.didExitFullScreenNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.measureSoon() }
                })
            }
            // Any split view: measuring again is cheap, and the sidebar moves the leading items.
            observers.append(center.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: nil,
                                                queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.measureSoon() }
            })
            measureSoon()
        }

        func measureSoon() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                self.measure()
            }
        }

        private func measure() {
            guard let window, let toolbar = window.toolbar else { return }
            var next = metrics
            for item in toolbar.items where !item.isHidden {
                let id = item.itemIdentifier.rawValue
                guard let view = item.view else { continue }
                observeWidth(of: item, view: view)
                guard !collapsedIDs.contains(id) else { continue }
                let key = widthKeys[id] ?? id
                if view.window != nil {
                    let width = view.convert(view.bounds, to: nil).width
                    // A title that comes back is a point wide until the toolbar has redrawn it.
                    if width > 1 { next.widths[key] = width }
                } else {
                    // AppKit overflowed the item and took its view out of the window. A title that
                    // grew then reports its new width, but buttons report less than in the toolbar.
                    next.widths[key] = max(next.widths[key] ?? 0, view.fittingSize.width)
                }
            }
            if let start = Self.itemsStart(in: toolbar) {
                // AppKit insets the last item from the window's trailing edge.
                next.available = window.frame.width - start - 8
            }
            guard next != metrics else { return }
            metrics = next
            onChange?(next)
        }

        /// Where the detail column's items begin: after the sidebar, or after the sidebar button
        /// once that ends further right. Neither depends on which of the app's items are shown.
        private static func itemsStart(in toolbar: NSToolbar) -> CGFloat? {
            guard let index = toolbar.items.firstIndex(where: { $0 is NSTrackingSeparatorToolbarItem }),
                  let separator = toolbar.items[index] as? NSTrackingSeparatorToolbarItem else { return nil }
            let splitView = separator.splitView
            var edges: [CGFloat] = toolbar.items[..<index].compactMap { item in
                guard !item.isHidden, let view = item.view, view.window != nil else { return nil }
                return view.convert(view.bounds, to: nil).maxX
            }
            if let sidebar = splitView.arrangedSubviews.first, !splitView.isSubviewCollapsed(sidebar) {
                edges.append(sidebar.convert(sidebar.bounds, to: nil).maxX)
            }
            return edges.max().map { $0 + 8 }
        }

        /// An item can change its width without the toolbar redrawing, such as the viewer's title
        /// while a photo loads. If it grows too wide, AppKit overflows items instead of resizing it.
        private func observeWidth(of item: NSToolbarItem, view: NSView) {
            if itemObservations[ObjectIdentifier(item)] == nil {
                itemObservations[ObjectIdentifier(item)] = item.observe(\.isVisible) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.measureSoon() }
                }
            }
            guard !observedViews.contains(view) else { return }
            observedViews.add(view)
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(itemFrameChanged),
                                                   name: NSView.frameDidChangeNotification, object: view)
        }

        @objc private func itemFrameChanged(_ notification: Notification) { measureSoon() }
    }
}
