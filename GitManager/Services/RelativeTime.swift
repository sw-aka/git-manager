import Foundation

public enum RelativeTime {
    /// Dates in the last few seconds, or slightly ahead because of clock differences, read as "just now".
    public static func string(_ date: Date, relativeTo now: Date = Date()) -> String {
        if abs(date.timeIntervalSince(now)) < 5 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
