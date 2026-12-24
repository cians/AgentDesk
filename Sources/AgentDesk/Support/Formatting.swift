import Foundation

extension Date {
    /// Compact age for sidebar rows: "刚刚", "5 分", "3 小时", "2 天", then the date.
    func compactAge(now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(self)
        switch seconds {
        case ..<60: return "刚刚"
        case ..<3_600: return "\(Int(seconds / 60)) 分"
        case ..<86_400: return "\(Int(seconds / 3_600)) 小时"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400)) 天"
        default:
            let isThisYear = Calendar.current.isDate(self, equalTo: now, toGranularity: .year)
            let style = Date.FormatStyle(locale: Locale(identifier: "zh_CN"))
            return formatted(isThisYear ? style.month(.defaultDigits).day() : style.year().month(.defaultDigits))
        }
    }

    /// Time until a quota resets: "5 天 20 小时后重置".
    func resetDescription(now: Date = .now) -> String {
        let minutes = Int(max(0, timeIntervalSince(now)) / 60)
        let (days, hours, rest) = (minutes / 1_440, minutes / 60 % 24, minutes % 60)
        if days > 0 { return hours > 0 ? "\(days) 天 \(hours) 小时后重置" : "\(days) 天后重置" }
        if hours > 0 { return rest > 0 ? "\(hours) 小时 \(rest) 分后重置" : "\(hours) 小时后重置" }
        return rest > 0 ? "\(rest) 分钟后重置" : "即将重置"
    }
}

extension Int {
    /// "73.5K", "1M", "820".
    var compactTokens: String {
        func trimmed(_ value: Double) -> String {
            value.formatted(.number.precision(.fractionLength(0...1)).grouping(.never))
        }
        switch self {
        case 999_950...: return trimmed(Double(self) / 1_000_000) + "M"
        case 1_000...: return trimmed(Double(self) / 1_000) + "K"
        default: return "\(self)"
        }
    }
}
