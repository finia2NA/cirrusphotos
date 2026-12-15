import Foundation
import SynologyAPI

/// Resolves selected still images through the shared selection verifier.
public struct SelectionDownloadResolver: Sendable {
    private let repository: CachedPhotosRepository

    public init(repository: CachedPhotosRepository) { self.repository = repository }

    public func resolve(_ selection: PhotoSelectionSnapshot) async -> [PhotoItem]? {
        await resolveStacks(selection)?.flatMap { $0 }
    }

    /// Each selected item with its stack's hidden files, shown file first; still images only.
    public func resolveStacks(_ selection: PhotoSelectionSnapshot) async -> [[PhotoItem]]? {
        guard let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(selection) else { return nil }
        return resolved.items.map { [$0] + (resolved.stackMembers[$0.id] ?? []) }
            .map { $0.filter(\.hasDisplayableStillImage) }
            .filter { !$0.isEmpty }
    }
}
