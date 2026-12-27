import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct TransferTimeTextTests {
    private static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return c
    }()

    private func date(_ d: Int, _ h: Int, _ m: Int, month: Int = 11, year: Int = 2026) -> Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: d, hour: h, minute: m))!
    }

    private func text(_ date: Date) -> String {
        // ICU versions differ in the space before AM/PM (U+0020, U+00A0 or U+202F).
        TransferTimeText.text(for: date, now: self.date(21, 16, 0), calendar: Self.calendar)
            .replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{A0}", with: " ")
    }

    @Test func today() { #expect(text(date(21, 15, 42)) == "3:42 PM") }
    @Test func todayJustAfterMidnight() { #expect(text(date(21, 0, 5)) == "12:05 AM") }
    @Test func yesterday() { #expect(text(date(20, 23, 59)) == "Yesterday, 11:59 PM") }
    @Test func older() { #expect(text(date(19, 9, 3)) == "Nov 19, 9:03 AM") }
    @Test func otherMonth() { #expect(text(date(3, 10, 14, month: 10)) == "Oct 3, 10:14 AM") }

    @Test func otherYear() {
        #expect(text(date(19, 9, 3, year: 2025)) == "Nov 19, 2025, 9:03 AM")
        #expect(text(date(1, 9, 3, month: 1, year: 2027)) == "Jan 1, 2027, 9:03 AM")
    }

    @Test func verdict() {
        #expect(TransferVerdict(errorCount: 0, transferredFiles: 0) == .done)
        #expect(TransferVerdict(errorCount: 0, transferredFiles: 3) == .done)
        #expect(TransferVerdict(errorCount: 2, transferredFiles: 1) == .partial)
        #expect(TransferVerdict(errorCount: 1, transferredFiles: 0) == .failed)
    }
}
