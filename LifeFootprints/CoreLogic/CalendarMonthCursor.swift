import Foundation

struct CalendarMonthCursor {
    let calendar: Calendar
    private(set) var interval: DateInterval?

    init(calendar: Calendar = .current) { self.calendar = calendar }

    mutating func advance(to date: Date) -> Bool {
        if let interval, date >= interval.start, date < interval.end { return false }
        let next = calendar.dateInterval(of: .month, for: date)
        let changed = next != interval
        interval = next
        return changed
    }
}
