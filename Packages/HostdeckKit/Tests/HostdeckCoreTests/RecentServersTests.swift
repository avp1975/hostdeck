import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct RecentServersTests {
    private func withStore(_ body: (RecentServers, UserDefaults) -> Void) {
        let name = "test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(RecentServers(defaults: defaults), defaults)
    }

    private func server(_ host: String) -> Server { Server(host: host, user: "u") }

    @Test func recordAndRead() {
        withStore { store, _ in
            let id = UUID()
            #expect(store.lastUsed(id) == nil)
            store.record(id, at: Date(timeIntervalSince1970: 1000))
            #expect(store.lastUsed(id) == Date(timeIntervalSince1970: 1000))
        }
    }

    @Test func persistsAcrossInstances() {
        withStore { store, defaults in
            let id = UUID()
            store.record(id, at: Date(timeIntervalSince1970: 5))
            #expect(RecentServers(defaults: defaults).lastUsed(id) == Date(timeIntervalSince1970: 5))
        }
    }

    @Test func forgetRemoves() {
        withStore { store, defaults in
            let id = UUID()
            store.record(id)
            store.forget(id)
            #expect(store.lastUsed(id) == nil)
            #expect(RecentServers(defaults: defaults).lastUsed(id) == nil)
        }
    }

    @Test func recentNewestFirstLimitedAndOnlyExisting() {
        withStore { store, _ in
            let servers = (0..<7).map { server("h\($0)") }
            for (i, s) in servers.enumerated() { store.record(s.id, at: Date(timeIntervalSince1970: Double(i))) }
            var tree = ServerTree()
            for s in servers where s.id != servers[6].id { tree.addServer(s, parent: nil) }
            let recent = store.recent(in: tree)
            #expect(recent.map(\.host) == ["h5", "h4", "h3", "h2", "h1"])
        }
    }

    // MARK: Text

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    private let locale = Locale(identifier: "en_US")
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
    private func text(_ d: Date?, now: Date) -> String {
        // The system time style separates "PM" with a narrow no-break space.
        LastUsedText.text(d, now: now, calendar: calendar, locale: locale)
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }

    @Test func textToday() {
        #expect(text(date(2026, 11, 27, 14, 2), now: date(2026, 11, 27, 18)) == "Today at 2:02 PM")
    }
    @Test func textYesterday() {
        #expect(text(date(2026, 11, 26, 23), now: date(2026, 11, 27, 1)) == "Yesterday")
    }
    @Test func textThisYear() {
        #expect(text(date(2026, 11, 12, 9), now: date(2026, 11, 27)) == "Nov 12")
    }
    @Test func textOlderYear() {
        #expect(text(date(2025, 11, 12), now: date(2026, 11, 27)) == "Nov 12, 2025")
    }
    @Test func textNil() {
        #expect(text(nil, now: date(2026, 11, 27)) == "—")
    }
    @Test func textThisYearUkrainian() {
        let uk = LastUsedText.text(date(2026, 11, 12, 9), now: date(2026, 11, 27), calendar: calendar, locale: Locale(identifier: "uk_UA"))
        #expect(uk == "12 \u{43B}\u{438}\u{441}\u{442}.")
    }
    @Test func textYesterdayAcrossNewYear() {
        #expect(text(date(2025, 12, 31, 23), now: date(2026, 1, 1, 8)) == "Yesterday")
    }
}
