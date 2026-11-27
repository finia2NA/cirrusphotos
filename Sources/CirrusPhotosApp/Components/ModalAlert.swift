import AppKit

/// Runs an app-modal warning alert whose buttons appear in `buttons` order and reports whether
/// the first one was chosen. `focusedAccessoryView` is shown below the text and takes
/// keyboard focus; `accessoryView` is shown without it.
@MainActor
@discardableResult
func runModalAlert(
    _ message: String,
    informativeText: String,
    buttons: [String],
    firstButtonIsDestructive: Bool = false,
    accessoryView: NSView? = nil,
    focusedAccessoryView: NSView? = nil
) -> Bool {
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = informativeText
    for (index, title) in buttons.enumerated() {
        let button = alert.addButton(withTitle: title)
        if index == 0 { button.hasDestructiveAction = firstButtonIsDestructive }
    }
    if let focusedAccessoryView {
        alert.accessoryView = focusedAccessoryView
        alert.window.initialFirstResponder = focusedAccessoryView
    } else if let accessoryView {
        alert.accessoryView = accessoryView
    }
    return alert.runModal() == .alertFirstButtonReturn
}
