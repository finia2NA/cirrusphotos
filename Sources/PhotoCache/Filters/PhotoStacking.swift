import Foundation

/// Which same-name groups of photos may form a stack.
public enum StackingCandidates: String, CaseIterable, Sendable {
    case off
    /// Only groups that contain a camera RAW file.
    case rawWithOthers
    case allPhotos

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .rawWithOthers: "RAW Files with Other Images"
        case .allPhotos: "All Photos"
        }
    }
}

/// What the members of a stack must share besides their folder.
public enum StackingMatch: String, CaseIterable, Sendable {
    case nameAndFolder
    /// Also capture times in which each file follows the previous one within `StackingRule.timeTolerance`.
    case nameFolderAndTime

    public var displayName: String {
        switch self {
        case .nameAndFolder: "Name and Folder"
        case .nameFolderAndTime: "Name, Folder and Capture Time"
        }
    }
}

/// Which member of a stack is shown.
public enum StackingDisplay: String, CaseIterable, Sendable {
    case processed
    case raw

    public var displayName: String {
        switch self {
        case .processed: "Processed Image"
        case .raw: "RAW"
        }
    }
}

/// An active stacking configuration; nil stands for stacking off.
public struct StackingRule: Equatable, Hashable, Sendable {
    public let candidates: StackingCandidates
    public let match: StackingMatch
    public let display: StackingDisplay
    /// The largest gap, in seconds, between consecutive capture times in a stack matched by time.
    /// The first and last file may lie further apart: a camera can take time to write each version.
    public static let timeTolerance: Int64 = 2

    public init?(candidates: StackingCandidates, match: StackingMatch, display: StackingDisplay) {
        guard candidates != .off else { return nil }
        self.candidates = candidates
        self.match = match
        self.display = display
    }
}
