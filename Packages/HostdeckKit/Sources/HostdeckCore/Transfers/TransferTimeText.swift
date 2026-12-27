import Foundation

/// The time shown in a transfer row: «3:42 PM» today, «Yesterday, 3:42 PM», «Nov 21, 3:42 PM»; with the
/// year if it is another one.
public enum TransferTimeText {
    public static func text(for date: Date, now: Date, calendar: Calendar = .current,
                            locale: Locale = Localized.locale) -> String {
        let time = date.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .hour().minute())
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if calendar.isDate(date, inSameDayAs: calendar.date(byAdding: .day, value: -1, to: now) ?? now) {
            return loc("Yesterday, \(time)")
        }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).day().month(.abbreviated)
        let day = date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
        return loc("\(day), \(time)")  // date, then time of day
    }
}
