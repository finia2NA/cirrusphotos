import Foundation

public struct DayJumpRequest: Equatable, Sendable {
    public let id: UUID
    public let dayID: String

    public init(dayID: String) {
        id = UUID()
        self.dayID = dayID
    }
}

public struct LibraryDay: Identifiable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int
    public let count: Int
    public let section: Int
    /// `yyyy-mm-dd`, formatted once: views and lookups read it on hot paths.
    public let id: String
    /// Chronological key (`yyyymmdd`) for hot paths; avoids formatting `id` strings.
    var sortKey: Int { year * 10_000 + month * 100 + day }
    public var monthLabel: String { String(format: "%04d / %02d", year, month) }

    public init(year: Int, month: Int, day: Int, count: Int, section: Int) {
        self.year = year; self.month = month; self.day = day
        self.count = count; self.section = section
        id = Self.dayID(year: year, month: month, day: day)
    }

    /// The `yyyy-mm-dd` day ID shared by timelines, metadata pages, filters and collection days.
    public static func dayID(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// The numbers of a `yyyy-mm-dd` day ID (four, two and two ASCII digits), or nil when it is
    /// not in that form. Callers validate the values themselves; this does not check the calendar.
    public static func components(dayID: String) -> (year: Int, month: Int, day: Int)? {
        let parts = dayID.utf8.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            var value = 0
            for byte in part {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
                value = value * 10 + Int(byte - UInt8(ascii: "0"))
            }
            numbers.append(value)
        }
        return (numbers[0], numbers[1], numbers[2])
    }

    /// The `sortKey` of a `yyyy-mm-dd` day ID, or nil when it is not in that form.
    static func sortKey(dayID: String) -> Int? {
        guard let (year, month, day) = components(dayID: dayID) else { return nil }
        return year * 10_000 + month * 100 + day
    }
}

/// Each populated day owns an equal interval, independent of its item count.
public struct Timeline: Sendable {
    public let days: [LibraryDay]
    public let yearStarts: [Int]
    public let monthStarts: [Int]

    public init(days: [LibraryDay]) {
        // A split day can appear in several API sections. Retain its first section
        // and the largest aggregate count reported by any contributing section.
        var unique: [Int: LibraryDay] = [:]
        for day in days {
            let key = day.sortKey
            guard let current = unique[key] else {
                unique[key] = day
                continue
            }
            unique[key] = LibraryDay(year: day.year, month: day.month, day: day.day,
                                     count: max(current.count, day.count),
                                     section: min(current.section, day.section))
        }
        let sorted = unique.values.sorted { $0.sortKey > $1.sortKey }
        self.days = sorted
        yearStarts = sorted.indices.filter { $0 == 0 || sorted[$0].year != sorted[$0 - 1].year }
        monthStarts = sorted.indices.filter {
            $0 == 0 || sorted[$0].year != sorted[$0 - 1].year || sorted[$0].month != sorted[$0 - 1].month
        }
    }

    public func index(at fraction: Double) -> Int? {
        guard !days.isEmpty, fraction.isFinite else { return nil }
        return min(days.count - 1, Int(max(0, min(1, fraction)) * Double(days.count)))
    }

    public func fraction(at index: Int) -> Double {
        guard !days.isEmpty else { return 0 }
        return (Double(index) + 0.5) / Double(days.count)
    }

    /// Keep a selected calendar day across a changed index. Dates are newest first, so the
    /// first day on or before `dayID` is found by binary search; views read this on every update.
    public func index(keeping dayID: String?) -> Int? {
        guard !days.isEmpty else { return nil }
        guard let dayID else { return 0 }
        guard let target = LibraryDay.sortKey(dayID: dayID) else {
            return days.firstIndex(where: { $0.id <= dayID }) ?? days.count - 1
        }
        var low = 0, high = days.count
        while low < high {
            let middle = (low + high) / 2
            if days[middle].sortKey <= target { high = middle } else { low = middle + 1 }
        }
        return low < days.count ? low : days.count - 1
    }
}
