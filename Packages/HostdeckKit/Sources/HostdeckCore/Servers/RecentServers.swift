import Foundation
import Observation

/// When each saved server was last connected to, kept in `UserDefaults`.
@MainActor @Observable public final class RecentServers {
    static let key = "servers.lastUsed"

    @ObservationIgnored private let defaults: UserDefaults
    private var times: [String: Double]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        times = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
    }

    public func lastUsed(_ id: UUID) -> Date? {
        times[id.uuidString].map { Date(timeIntervalSince1970: $0) }
    }

    public func record(_ id: UUID, at date: Date = Date()) {
        times[id.uuidString] = date.timeIntervalSince1970
        defaults.set(times, forKey: Self.key)
    }

    public func forget(_ id: UUID) {
        guard times.removeValue(forKey: id.uuidString) != nil else { return }
        defaults.set(times, forKey: Self.key)
    }

    /// The most recently used servers that still exist in `tree`, newest first.
    public func recent(in tree: ServerTree, limit: Int = 5) -> [Server] {
        let used: [(server: Server, time: Double)] = tree.allServers().compactMap { entry in
            times[entry.server.id.uuidString].map { (entry.server, $0) }
        }
        return used.sorted { $0.time > $1.time }.prefix(max(limit, 0)).map(\.server)
    }
}

public enum LastUsedText {
    /// "Today, 2:02 PM" / "Yesterday" / "Nov 12" (this year) / "Nov 12, 2025" / "—" (nil).
    public static func text(_ date: Date?, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard let date else { return loc("—") }
        var calendar = calendar
        calendar.locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            let time = date.formatted(
                Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
            return loc("Today, \(time)")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return loc("Yesterday")
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let template = sameYear ? "MMMd" : "yMMMd"
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }
}
