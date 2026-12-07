import Foundation

// MARK: - Days, weeks and which rows apply
//
// Dates are "YYYY-MM-DD" strings in the studio's time zone
// (`ShiftTasks.chicagoCalendar`). Arithmetic goes through noon of the day so
// a daylight saving change never moves a date.

nonisolated extension ShiftAdmin {

    // MARK: Dates

    /// Today in the studio's time zone.
    static func today(now: Date = Date()) -> String {
        ShiftTasks.chicagoDay(now)
    }

    /// The date when `raw` is a real calendar date, else nil.
    static func cleanDate(_ raw: String?) -> String? {
        guard let raw, let parts = dateParts(raw) else { return nil }
        guard let noon = noon(parts) else { return nil }
        let back = ShiftTasks.chicagoCalendar.dateComponents([.year, .month, .day], from: noon)
        return back.year == parts.year && back.month == parts.month && back.day == parts.day ? raw : nil
    }

    /// Noon of a date in the studio's time zone.
    static func noon(of date: String) -> Date? {
        dateParts(date).flatMap(noon)
    }

    /// `date` moved by `days` (negative goes back). "" for a bad date.
    static func addDays(_ date: String, _ days: Int) -> String {
        guard let noon = noon(of: date),
              let moved = ShiftTasks.chicagoCalendar.date(byAdding: .day, value: days, to: noon) else { return "" }
        return ShiftTasks.chicagoDay(moved)
    }

    /// ISO weekday, 1 (Monday) to 7 (Sunday). 0 for a bad date.
    static func isoWeekday(_ date: String) -> Int {
        guard let noon = noon(of: cleanDate(date) ?? "") else { return 0 }
        let weekday = ShiftTasks.chicagoCalendar.component(.weekday, from: noon) // 1 is Sunday
        return (weekday + 5) % 7 + 1
    }

    /// The seven dates, Monday to Sunday, of the week holding `date`.
    static func weekOf(_ date: String) -> [String] {
        let dow = isoWeekday(date)
        guard dow > 0 else { return [] }
        let monday = addDays(date, -(dow - 1))
        return (0..<7).map { addDays(monday, $0) }
    }

    /// Year, month and day of a "YYYY-MM-DD" string, without checking the calendar.
    static func dateParts(_ raw: String) -> (year: Int, month: Int, day: Int)? {
        let pieces = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard raw.count == 10, pieces.count == 3,
              pieces[0].count == 4, pieces[1].count == 2, pieces[2].count == 2,
              pieces.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(pieces[0]), let month = Int(pieces[1]), let day = Int(pieces[2]) else { return nil }
        return (year, month, day)
    }

    private static func noon(_ parts: (year: Int, month: Int, day: Int)) -> Date? {
        guard (1...12).contains(parts.month), (1...31).contains(parts.day) else { return nil }
        var components = DateComponents()
        components.year = parts.year
        components.month = parts.month
        components.day = parts.day
        components.hour = 12
        return ShiftTasks.chicagoCalendar.date(from: components)
    }

    // MARK: Which rows apply

    /// Does `row` apply on `date`? One-day rows on their day; repeating rows
    /// inside their From and Until, not on a skipped day, and for weekly
    /// rows on one of their weekdays.
    static func appliesOn(_ row: ShiftAssignment, _ date: String) -> Bool {
        guard let date = cleanDate(date) else { return false }
        switch row.repeats {
        case .once:
            return row.onDate == date
        case .daily, .weekly:
            if let starts = row.startsOn, date < starts { return false }
            if let ends = row.endsOn, date > ends { return false }
            if row.skipDates.contains(date) { return false }
            if row.repeats == .weekly { return row.weekdays.contains(isoWeekday(date)) }
            return true
        }
    }

    /// The repeating rows of a manual task that are skipped on `date` and
    /// would apply there otherwise.
    static func skippedOn(_ rows: [ShiftAssignment], taskID: String, date: String) -> [ShiftAssignment] {
        rows.filter { row in
            guard row.taskID == taskID, row.isRepeating, row.skipDates.contains(date) else { return false }
            var unskipped = row
            unskipped.skipDates = []
            return appliesOn(unskipped, date)
        }
    }

    /// A day's items of each manual task (a task can be assigned twice).
    static func tickedOn(_ items: [ShiftDayItem]) -> [String: [ShiftDayItem]] {
        var map: [String: [ShiftDayItem]] = [:]
        for item in items {
            guard let taskID = item.taskID else { continue }
            map[taskID, default: []].append(item)
        }
        return map
    }

    // MARK: The day's list, worked out here

    /// The rows that apply on `date`, resolved and in the server's order:
    /// opening, then every shift, then closing; then by time (no time
    /// last); then manual tasks in manual order, own tasks after; then when
    /// the row was added, then id. A manual task no longer in the manual is
    /// left out. `done` is not filled in. The server does this for the
    /// iPad; the DEBUG stand-in uses it to answer like the server.
    static func resolve(_ rows: [ShiftAssignment], library: ShiftLibraryIndex, date: String) -> [ShiftDayItem] {
        struct Entry {
            let item: ShiftDayItem
            let position: Int
            let created: String
        }
        var entries: [Entry] = []
        for row in rows where appliesOn(row, date) {
            if let taskID = row.taskID {
                guard let task = library[taskID] else { continue }
                let when = fixedWhen(task.part) ?? row.shift
                entries.append(Entry(item: ShiftDayItem(
                    key: row.id, taskID: taskID, text: task.text, note: row.note, time: row.atTime, when: when,
                    repeats: row.repeats, part: task.part, groupID: task.groupID, groupTitle: task.groupTitle,
                    employeeID: row.employeeID
                ), position: task.position, created: row.createdAt ?? ""))
            } else if let text = row.text {
                entries.append(Entry(item: ShiftDayItem(
                    key: row.id, taskID: nil, text: text, note: row.note, time: row.atTime, when: row.shift,
                    repeats: row.repeats, part: "assigned", employeeID: row.employeeID
                ), position: Int.max, created: row.createdAt ?? ""))
            }
        }
        func rank(_ when: String?) -> Int { when == "opening" ? 0 : when == "closing" ? 2 : 1 }
        entries.sort { x, y in
            if rank(x.item.when) != rank(y.item.when) { return rank(x.item.when) < rank(y.item.when) }
            if x.item.time != y.item.time {
                guard let xt = x.item.time else { return false }
                guard let yt = y.item.time else { return true }
                return xt < yt
            }
            if x.position != y.position { return x.position < y.position }
            if x.created != y.created { return x.created < y.created }
            return x.item.key < y.item.key
        }
        return entries.map(\.item)
    }

    /// "opening" or "closing" for a part that decides who sees its tasks, else nil.
    static func fixedWhen(_ part: String?) -> String? {
        part == "opening" || part == "closing" ? part : nil
    }
}

/// The manual's assignable tasks by id, from the library's groups. The
/// first time an id appears wins.
nonisolated struct ShiftLibraryIndex: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var id: String
        var text: String
        var part: String
        var groupID: String
        var groupTitle: String
        /// Order across the whole manual.
        var position: Int
    }

    private(set) var entries: [String: Entry] = [:]

    init(_ groups: [ShiftLibraryGroup] = []) {
        var position = 0
        for group in groups {
            for task in group.tasks {
                if entries[task.id] == nil {
                    entries[task.id] = Entry(id: task.id, text: task.text, part: group.part,
                                             groupID: group.groupID, groupTitle: group.title, position: position)
                }
                position += 1
            }
        }
    }

    subscript(id: String) -> Entry? { entries[id] }
}
