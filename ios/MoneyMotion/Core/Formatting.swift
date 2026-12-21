import Foundation

/// "-$2,177.03": same as formatCents in lib/core/money.ts.
func dollars(_ cents: Int, signed: Bool = false) -> String {
    let amount = (Decimal(cents.magnitude) / 100)
        .formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    if cents < 0 { return "-" + amount }
    return signed && cents > 0 ? "+" + amount : amount
}

/// Calendar dates as the "YYYY-MM-DD" strings everything else uses.
enum LocalDate {
    private static let months = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    static func today(_ now: Date = .now, in timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    /// "2026-12" or "2026-12-31" -> 12
    static func monthNumber(_ iso: String) -> Int {
        let parts = iso.split(separator: "-")
        return parts.count > 1 ? min(max(Int(parts[1]) ?? 1, 1), 12) : 1
    }

    static func monthName(_ iso: String) -> String { months[monthNumber(iso) - 1] }

    /// "12/31"
    static func numeric(_ date: String) -> String {
        "\(monthNumber(date))/\(Int(date.suffix(2)) ?? 0)"
    }

    /// "Dec 31", or "Jan 4, 2027" when that isn't `today`'s year.
    static func short(_ date: String, today: String? = nil) -> String {
        let label = "\(monthName(date).prefix(3)) \(Int(date.suffix(2)) ?? 0)"
        guard let today, today.prefix(4) != date.prefix(4) else { return label }
        return "\(label), \(date.prefix(4))"
    }

    /// "Sat, Dec 20", with the year when it isn't `today`'s.
    static func dayHeader(_ date: String, today: String) -> String {
        let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let weekday = calendar.component(.weekday, from: self.date(date))
        return "\(weekdays[weekday - 1]), \(short(date, today: today))"
    }

    /// Noon on that calendar day, here: for DatePicker, which wants a Date.
    static func date(_ iso: String) -> Date {
        let p = iso.split(separator: "-").compactMap { Int($0) }
        let parts = DateComponents(year: p.first, month: p.count > 1 ? p[1] : 1, day: p.count > 2 ? p[2] : 1, hour: 12)
        return calendar.date(from: parts) ?? .now
    }

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }
}
