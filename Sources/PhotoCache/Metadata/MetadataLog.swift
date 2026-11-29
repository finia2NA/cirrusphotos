import Foundation
import SynologyAPI

/// Privacy-safe descriptions for metadata diagnostics. A collection is its kind with numeric IDs
/// (`PhotoCollectionDescriptor.rawValue`), a day its capture-day ID, an error its type and case
/// (`logSummary`). Nothing here reads names, filenames, sharing references or server text, so
/// every value may be logged with `privacy: .public`.
enum MetadataLog {
    static func collection(_ collection: PhotoCollectionDescriptor) -> String {
        "collection=\(collection.rawValue)"
    }

    /// One day page: its collection, day, offset and the day count the request names.
    static func page(_ address: DayPageAddress, count: Int? = nil) -> String {
        "\(collection(address.collection)) day=\(address.day.id) offset=\(address.offset)" + (count.map { " count=\($0)" } ?? "")
    }

    /// The page a timeline section names; sections that are no valid address keep their offset.
    static func page(_ section: TimelineSection, collection: PhotoCollectionDescriptor) -> String {
        if let address = try? DayPageAddress(section: section, collection: collection) {
            return page(address, count: section.list.first?.itemCount)
        }
        let day = section.list.first.flatMap { try? CaptureDay(year: $0.year, month: $0.month, day: $0.day) }?.id ?? "invalid"
        return "\(Self.collection(collection)) day=\(day) offset=\(section.offset)"
    }

    /// A day range, newest first, with the number of distinct days.
    static func days(_ days: some Sequence<CaptureDay>) -> String {
        let sorted = Set(days).sorted(by: >)
        guard let newest = sorted.first, let oldest = sorted.last else { return "days=none" }
        return newest == oldest ? "days=\(newest.id)" : "days=\(newest.id)...\(oldest.id) (\(sorted.count))"
    }
}
