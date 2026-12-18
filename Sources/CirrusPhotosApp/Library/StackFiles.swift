import Foundation
import PhotoCache

/// The hidden files behind the shown items of a stacked view; empty in other views.
struct StackFiles {
    var members: [Int64: [Int64]] = [:]
    var summaries: [Int64: PhotoStackSummary] = [:]

    /// The hidden files of the stack shown as `itemID`, with an empty name where none is known.
    func hidden(behind itemID: Int64) -> [(id: Int64, filename: String)] {
        let ids = members[itemID] ?? []
        // The summary lists the shown file first.
        let names = Array((summaries[itemID]?.filenames ?? []).dropFirst())
        return ids.enumerated().map { ($0.element, names.indices.contains($0.offset) ? names[$0.offset] : "") }
    }

    /// The files `selected` stands for. `membership` holds the shown item IDs in ordinal order.
    func count(selected: IndexSet, membership: [[Int64]]?) -> Int {
        guard !members.isEmpty, let membership else { return selected.count }
        var total = selected.count, start = 0
        for ids in membership {
            let section = start..<(start + ids.count)
            start = section.upperBound
            for range in selected.rangeView(of: section) {
                for ordinal in range { total += members[ids[ordinal - section.lowerBound]]?.count ?? 0 }
            }
        }
        return total
    }
}
