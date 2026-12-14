import Foundation
import SynologyAPI

/// Groups photos into stacks: same folder, same filename stem and, when the rule asks,
/// capture times close together. The caller passes only items that match the active filter.
enum PhotoStackGrouper {
    /// The stacks among `values`, as indices into it, the shown member first.
    /// Items outside every returned stack stay unstacked.
    static func stacks(_ values: [LibraryFilterValues], itemIDs: [Int64], rule: StackingRule) -> [[Int]] {
        precondition(values.count == itemIDs.count)
        var groups: [GroupKey: [Int]] = [:]
        for (index, value) in values.enumerated() {
            guard value.mediaKind == .photo, let folderID = value.folderID,
                  let stem = stem(value.filename) else { continue }
            groups[GroupKey(folderID: folderID, stem: stem), default: []].append(index)
        }
        var result: [[Int]] = []
        for group in groups.values where group.count > 1 {
            for cluster in clusters(group, values: values, match: rule.match) where cluster.count > 1 {
                if rule.candidates == .rawWithOthers && !cluster.contains(where: { isRAW(values[$0]) }) { continue }
                result.append(cluster.sorted { precedes($0, $1, values: values, itemIDs: itemIDs, display: rule.display) })
            }
        }
        return result
    }

    private struct GroupKey: Hashable {
        let folderID: Int64
        let stem: String
    }

    /// The filename without its last extension, lowercased; nil without a name.
    static func stem(_ filename: String?) -> String? {
        guard let filename, !filename.isEmpty else { return nil }
        let base = filename.lastIndex(of: ".").map { String(filename[..<$0]) } ?? filename
        return base.isEmpty ? nil : base.lowercased()
    }

    private static func clusters(_ group: [Int], values: [LibraryFilterValues], match: StackingMatch) -> [[Int]] {
        guard match == .nameFolderAndTime else { return [group] }
        let sorted = group.sorted { values[$0].captureTime < values[$1].captureTime }
        var result: [[Int]] = []
        var current: [Int] = []
        for index in sorted {
            if let last = current.last, values[index].captureTime - values[last].captureTime > StackingRule.timeTolerance {
                result.append(current)
                current = []
            }
            current.append(index)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func isRAW(_ value: LibraryFilterValues) -> Bool {
        value.fileExtension.map(PhotoItem.isRAWExtension) ?? false
    }

    /// Lower ranks are shown first. Processed images prefer TIFF, JPEG, HEIC, then PNG.
    private static func processedRank(_ pathExtension: String) -> Int {
        switch pathExtension {
        case "tif", "tiff": 0
        case "jpg", "jpeg", "jpe": 1
        case "heic", "heif", "hif": 2
        case "png": 3
        default: 4
        }
    }

    private static func rank(_ value: LibraryFilterValues, display: StackingDisplay) -> (Int, String) {
        let pathExtension = value.fileExtension?.lowercased() ?? ""
        let raw = PhotoItem.isRAWExtension(pathExtension)
        switch display {
        case .processed:
            return raw ? (5, pathExtension) : (processedRank(pathExtension), "")
        case .raw:
            if raw { return pathExtension == "dng" ? (0, "") : (1, pathExtension) }
            return (2 + processedRank(pathExtension), "")
        }
    }

    private static func precedes(_ lhs: Int, _ rhs: Int, values: [LibraryFilterValues], itemIDs: [Int64],
                                 display: StackingDisplay) -> Bool {
        let left = rank(values[lhs], display: display), right = rank(values[rhs], display: display)
        if left.0 != right.0 { return left.0 < right.0 }
        if left.1 != right.1 { return left.1 < right.1 }
        let order = (values[lhs].filename ?? "").localizedStandardCompare(values[rhs].filename ?? "")
        if order != .orderedSame { return order == .orderedAscending }
        return itemIDs[lhs] < itemIDs[rhs]
    }
}
