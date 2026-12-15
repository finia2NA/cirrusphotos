import Foundation
import SynologyAPI

/// A file type that Download and Edit With can pick from a stack: any camera RAW, or one
/// processed format with its spellings joined (JPG and JPEG, HEIC and HIF, TIF and TIFF).
enum PhotoFileKind: Hashable, Comparable {
    case raw
    case format(String)

    init?(fileExtension: String) {
        let lowered = fileExtension.lowercased()
        guard !lowered.isEmpty else { return nil }
        if PhotoItem.rawExtensions.contains(lowered) { self = .raw; return }
        switch lowered {
        case "jpg", "jpeg", "jpe": self = .format("JPEG")
        case "heic", "heif", "hif": self = .format("HEIC")
        case "tif", "tiff": self = .format("TIFF")
        default: self = .format(lowered.uppercased())
        }
    }

    init?(filename: String?) {
        guard let filename else { return nil }
        self.init(fileExtension: URL(fileURLWithPath: filename).pathExtension)
    }

    var title: String {
        switch self {
        case .raw: "RAW"
        case .format(let name): name
        }
    }

    /// RAW first, then formats by name.
    static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.raw, .raw): false
        case (.raw, _): true
        case (_, .raw): false
        case (.format(let left), .format(let right)): left < right
        }
    }

    /// The kinds among `fileExtensions`, each with its first extension for finding editors.
    static func choices(_ fileExtensions: [String]) -> [(kind: PhotoFileKind, fileExtension: String)] {
        var first: [PhotoFileKind: String] = [:]
        for fileExtension in fileExtensions {
            guard let kind = PhotoFileKind(fileExtension: fileExtension), first[kind] == nil else { continue }
            first[kind] = fileExtension
        }
        return first.keys.sorted().map { ($0, first[$0]!) }
    }

    /// The kinds to offer for `stacks` (each a stack's file extensions) and `singles` (the
    /// extensions of selected files outside stacks): none unless a stack holds two kinds.
    static func offered(stacks: [[String]], singles: [String] = []) -> [(kind: PhotoFileKind, fileExtension: String)] {
        guard stacks.contains(where: { choices($0).count > 1 }) else { return [] }
        return choices(stacks.flatMap { $0 } + singles)
    }
}
