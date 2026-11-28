import Foundation
import SynologyAPI

extension Int64 {
    /// The byte count as a file size, such as "1.2 MB".
    var fileSizeText: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}

enum InfoPanelFormatting {
    static func dayRange(newest: String?, oldest: String?,
                         locale: Locale = .current) -> String? {
        guard let newest, let oldest,
              let newestDate = dayIDFormatter().date(from: newest),
              let oldestDate = dayIDFormatter().date(from: oldest) else { return nil }
        if newest == oldest {
            return localizedDay(newestDate, withYear: true, locale: locale)
        }
        let calendar = Calendar.utcGregorian
        let sameYear = calendar.component(.year, from: newestDate) ==
            calendar.component(.year, from: oldestDate)
        let older = localizedDay(oldestDate, withYear: !sameYear, locale: locale)
        let newer = localizedDay(newestDate, withYear: true, locale: locale)
        return "\(older) – \(newer)"
    }

    static func singleDateTime(_ time: Int64, locale: Locale = .current) -> String {
        DateFormatter.make(.styles(date: .long, time: .medium), locale: locale).string(from: Date(timeIntervalSince1970: TimeInterval(time)))
    }

    static func singleDate(_ time: Int64, locale: Locale = .current) -> String {
        DateFormatter.make(.styles(date: .long, time: .none), locale: locale).string(from: Date(timeIntervalSince1970: TimeInterval(time)))
    }

    static func byteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useAll]
        return formatter.string(fromByteCount: bytes)
    }

    static func megapixels(width: Int, height: Int) -> String? {
        guard width > 0, height > 0 else { return nil }
        let count = Int((Double(width) * Double(height)) / 1_000_000)
        return "\(count) MP"
    }

    static func formatBadge(filename: String) -> String? {
        let ext = (filename as NSString).pathExtension.uppercased()
        guard !ext.isEmpty else { return nil }
        switch ext {
        case "HEIC", "HEIF", "HIF": return "HEIF"
        case "JPG", "JPEG": return "JPEG"
        case "TIF", "TIFF": return "TIFF"
        default: return ext
        }
    }

    static func apertureValue(_ value: String) -> String {
        guard value.count > 1, value.hasPrefix("F") else { return value }
        return "f/" + value.dropFirst()
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Formats and parses `yyyy-MM-dd` day IDs on the UTC calendar.
    static func dayIDFormatter() -> DateFormatter {
        .make(.fixed("yyyy-MM-dd"), locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func localizedDay(_ date: Date, withYear: Bool, locale: Locale) -> String {
        DateFormatter.make(.template(withYear ? "MMM d, yyyy" : "MMM d"), locale: locale).string(from: date)
    }
}
