import AppKit
import SwiftUI

extension View {
    /// Calls `perform` when the user clicks this sidebar row while it is already selected.
    /// The table reports no selection change for that click, so the row tracks it itself.
    func onSidebarReselect(isSelected: @escaping () -> Bool, perform: @escaping () -> Void) -> some View {
        background(SidebarReselectTracker(isSelected: isSelected, onReselect: perform))
    }
}

private struct SidebarReselectTracker: NSViewRepresentable {
    let isSelected: () -> Bool
    let onReselect: () -> Void

    func makeNSView(context: Context) -> SidebarReselectAnchorView {
        let view = SidebarReselectAnchorView()
        view.isSelected = isSelected; view.onReselect = onReselect
        return view
    }

    func updateNSView(_ view: SidebarReselectAnchorView, context: Context) {
        view.isSelected = isSelected; view.onReselect = onReselect
    }
}

/// Watches left mouse-downs on its row. Whether the row was selected is read at mouse-down,
/// before the table handles the click. A click on an unselected row passes through to the
/// table untouched. A click on the selected row is tracked here, because the table's own
/// tracking loop would hide its mouse-up from the monitor; a release inside the row reports it.
@MainActor
final class SidebarReselectAnchorView: NSView {
    var isSelected: (() -> Bool)?
    var onReselect: (() -> Void)?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.handleMouseDown(event)
        }
    }

    private func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        guard event.window === window, !event.modifierFlags.contains(.control),
              !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift),
              isInRow(event), isSelected?() == true else { return event }
        trackClick()
        return nil
    }

    private func isInRow(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), visibleRect.contains(point), let parent = superview,
              let content = window?.contentView,
              let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)) else { return false }
        return hit === parent || hit.isDescendant(of: parent) || parent.isDescendant(of: hit)
    }

    /// Waits for the mouse-up; releasing outside the row cancels the click.
    private func trackClick() {
        guard let window else { return }
        var released: NSEvent?
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { released = next; break }
        }
        var ancestor = superview
        while let view = ancestor, !(view is NSTableView) { ancestor = view.superview }
        if let table = ancestor { window.makeFirstResponder(table) }
        guard let released else { return }
        let point = convert(released.locationInWindow, from: nil)
        if bounds.contains(point) { onReselect?() }
    }

    isolated deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
