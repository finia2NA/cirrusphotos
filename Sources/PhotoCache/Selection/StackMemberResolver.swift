import Foundation
import SynologyAPI

/// Resolves the hidden members of one item's stack in a stacked view, for paths that act on a
/// single shown item rather than a browser selection, such as the viewer.
public struct StackMemberResolver: Sendable {
    private let repository: CachedPhotosRepository

    public init(repository: CachedPhotosRepository) { self.repository = repository }

    /// The members that change together with an open viewer's item. The viewer can still show an item
    /// its stacked view has dropped, such as a rated one in an unrated view. The result is then nil,
    /// because the stack's other files are no longer known.
    public func membersToChange(with itemID: Int64, in collection: PhotoCollectionDescriptor) async -> [PhotoItem]? {
        guard let members = await members(of: itemID, in: collection),
              await repository.stackedViewShows(itemID, in: collection) else { return nil }
        return members
    }

    /// The verified members, without the item itself: empty outside a stack, nil when a member
    /// cannot be verified or the stack changed while reading.
    public func members(of itemID: Int64, in collection: PhotoCollectionDescriptor) async -> [PhotoItem]? {
        guard collection.isLibraryFilter else { return [] }
        guard let sourceChecks = await repository.stackMemberSourceChecks(of: itemID, in: collection) else { return nil }
        guard let memberIDs = sourceChecks.stackMemberIDs[itemID] else { return [] }
        guard let pages = await repository.readSelectionSourceChecks(sourceChecks.checks) else { return nil }
        var items: [Int64: PhotoItem] = [:]
        for (check, page) in pages {
            for (offset, _) in check.offsetsAndIDs {
                if let item = page.slot(at: offset)?.item { items[item.id] = item }
            }
        }
        let members = memberIDs.compactMap { items[$0] }
        guard members.count == memberIDs.count,
              await repository.stackMemberSourceChecks(of: itemID, in: collection)?.stackMemberIDs[itemID] == memberIDs
        else { return nil }
        return members
    }
}
