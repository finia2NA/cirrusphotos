import Foundation

extension DateFormatter {
    public enum Pattern {
        case styles(date: DateFormatter.Style, time: DateFormatter.Style)
        /// A fixed `dateFormat`, such as `yyyy-MM-dd`.
        case fixed(String)
        /// A localized format from a template, such as `MMM d, yyyy`.
        case template(String)
    }

    /// A new formatter. UTC by default: capture times hold Synology's wall clock in epoch form.
    /// Formatters are not thread-safe; callers own the returned instance.
    public static func make(_ pattern: Pattern, locale: Locale = .current,
                            timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        switch pattern {
        case .styles(let date, let time): formatter.dateStyle = date; formatter.timeStyle = time
        case .fixed(let format): formatter.dateFormat = format
        case .template(let template): formatter.setLocalizedDateFormatFromTemplate(template)
        }
        return formatter
    }
}

public enum CaptureWallTimeFormatter {
    public static func make(locale: Locale = .current) -> DateFormatter {
        .make(.styles(date: .medium, time: .short), locale: locale)
    }
}
