import AppKit
import SwiftUI

/// Decides which toolbar items the app hides in its own More menu when the window is too narrow.
///
/// AppKit's overflow menu collapses every flexible space once one item overflows, which leaves the
/// trailing items stranded next to the title. The toolbar therefore never overflows: the shell
/// hides or narrows the items that do not fit and offers hidden ones in a More menu.
enum ToolbarFit {
    /// The space AppKit puts between adjacent items.
    static let spacing: CGFloat = 4
    /// Room kept free beyond the measured widths, so that AppKit itself never overflows.
    static let margin: CGFloat = 24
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
            let total = shown.reduce(0) { $0 + (widths[$1] ?? 0) } + spacing * CGFloat(max(shown.count - 1, 0))
            return total + margin <= available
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

/// Measures the window's toolbar: the width between its first item and the window's trailing edge,
/// and the width of every visible item. Hidden and collapsed items keep the width they last had
/// while shown.
struct ToolbarFitReader: NSViewRepresentable {
    /// The leading items, in toolbar order. The first visible one marks where items start.
    let leadingIDs: [String]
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
        view.leadingIDs = leadingIDs
        view.collapsedIDs = collapsedIDs
        view.widthKeys = widthKeys
        view.onChange = onChange
        view.measureSoon()
    }

    final class ReaderView: NSView {
        var leadingIDs: [String] = []
        var collapsedIDs: Set<String> = []
        var widthKeys: [String: String] = [:]
        var onChange: ((ToolbarFitMetrics) -> Void)?
        private var metrics = ToolbarFitMetrics()
        private var leadingStart: CGFloat?
        private var observers: [NSObjectProtocol] = []
        private var pending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.measureSoon() }
            })
            observers.append(center.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: nil,
                                                queue: .main) { [weak self] _ in
                // Any split view: measuring again is cheap, and the sidebar moves the leading items.
                MainActor.assumeIsolated {
                    self?.leadingStart = nil
                    self?.measureSoon()
                }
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
            var firstLeading: (index: Int, minX: CGFloat)?
            for item in toolbar.items where !item.isHidden {
                let id = item.itemIdentifier.rawValue
                guard let view = item.view, view.window != nil else { continue }
                let frame = view.convert(view.bounds, to: nil)
                guard frame.width > 0 else { continue }
                if !collapsedIDs.contains(id) { next.widths[widthKeys[id] ?? id] = frame.width }
                if let index = leadingIDs.firstIndex(of: id), index < firstLeading?.index ?? .max {
                    firstLeading = (index, frame.minX)
                }
            }
            // Leading items begin where the detail column's toolbar section begins; it moves only
            // when the sidebar does.
            if let firstLeading { leadingStart = firstLeading.minX }
            if let leadingStart {
                // AppKit insets the last item from the window's trailing edge.
                next.available = window.frame.width - leadingStart - 8
            }
            guard next != metrics else { return }
            metrics = next
            onChange?(next)
        }
    }
}
