import Foundation
import PhotoCache
import SynologyAPI

/// The text form of a selection: one `filename,id` line per item, with no header row. Copy and
/// drag both put it on the pasteboard beside any file representation, and the receiver picks.
enum SelectionText {
    /// Each item's line is followed by those of its stack's hidden files.
    static func csv(for items: [PhotoItem], stacks: StackFiles = StackFiles()) -> String {
        items.flatMap { [($0.id, $0.filename ?? "")] + stacks.hidden(behind: $0.id) }
            .map { id, filename in "\(field(filename)),\(id)" }.joined(separator: "\n")
    }

    private static func field(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Resolves the captured selection, including unloaded items. A snapshot's session
    /// registrations are released by resolving, so each use needs its own capture.
    static func resolve(_ selection: PhotoSelectionSnapshot, repository: CachedPhotosRepository) async -> String? {
        guard let items = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection)?.itemsIncludingStackMembers,
              !items.isEmpty else { return nil }
        return csv(for: items)
    }
}
