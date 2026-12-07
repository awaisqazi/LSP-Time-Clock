import Foundation

// MARK: - Wording
//
// Every line a person reads on the Shift Tasks screen. The words match the
// website's (`src/lib/dashboard/shiftTasks.js` and
// `src/lib/opsManual/schema.js`) wherever a control is the same, and the
// spec's lines everywhere else. Sentence case, plain English.

nonisolated extension ShiftAdmin {

    // MARK: Fixed lines

    static let introLine = "Assign what coordinators should focus on, for one day or on repeat. Changes here also show in the admin portal on the website."
    static let demoLine = "Demo data. Nothing here is saved."
    static let pastDayLine = "This day has passed, so its tasks can no longer be changed."
    static let needsCloudSyncLine = "Shift tasks need Cloud Sync."
    static let noConnectionLine = "No connection"
    static let cachedPlanLine = "No connection. This is today's list as this iPad last saw it. Changes need the internet."
    static let couldNotLoadLine = "Could not load the shift tasks."
    static let droppedLine = "The connection dropped while saving, so this iPad cannot tell if the change went through. Check the list when it is back, and make the change again if it is missing."
    static let noConnectionSaveLine = "No connection, so nothing was saved. Changes need the internet."
    static let notSwitchedOnLine = "Shift task editing is not switched on yet. The website's database needs an update first."
    static let forbiddenLine = "This iPad's account is not allowed to change shift tasks."
    static let notEditorLine = "This badge cannot change the shift tasks. Nothing was saved. The list of people who can is kept in the admin portal, under Shift Tasks."
    static let noManualLine = "There is no operations manual in the database yet, so there is nothing to assign."
    static let tooManyLine = "There are 300 assigned tasks already. Remove some you no longer need first."
    static let changedEditorLine = "This task was changed in the admin portal while you had it open. These are the latest values. Make your change again if it is still needed."
    static let changedOneTapLine = "This task was changed in the admin portal while you had it open. The list shows the latest."
    static let notFoundLine = "This task was removed in the admin portal in the meantime."
    static let badAssignmentLine = "The server did not accept this change, so nothing was saved. Check the task and try again."
    static let badTaskLine = "This task is no longer in the manual, so it cannot be assigned. Nothing was saved."
    static let badEmployeeLine = "That coordinator can no longer be picked. Choose someone else. Nothing was saved."
    static let unexpectedSaveLine = "Something went wrong, so nothing was saved. Try again."
    static let busySaveLine = "The server is busy, so nothing was saved. Try again in a moment."
    static let historyFailedLine = "Could not load the recent changes."
    static let badgeNoConnectionLine = "No connection, so the badge cannot be checked. Changes need the internet."

    static let confirmTitle = "Save this change?"
    static let warningLine = "This also changes the admin portal on the website. Coordinators will see it on their phones and on this iPad."
    static let alreadyTickedLine = "It is already ticked for this day. The changed copy will show as not done."
    static let scanTitle = "Scan your badge to save"
    static let scanHint = "Only people on the editors list can change the shift tasks."
    static let checkingBadgeLine = "Checking badge"

    static let emptyRepeatingLine = "Nothing repeats yet. On the By day tab, tick a task or add your own, open its options, and pick Every week on or Every day."
    static let goneTaskTitle = "A task no longer in the manual"
    static let goneTaskLine = "It is no longer in the manual, so coordinators do not see it."
    static let libraryTitle = "Pick from the manual"
    static let skippedTodayLine = "Skipped for this day only."
    static let anyCoordinator = "Any coordinator"
    static let goneCoordinator = "Someone no longer on the Time Clock"
    static let textPlaceholder = "Like Refill the water station"
    static let notePlaceholder = "Like use the blue cloths"

    /// "You are editing test assignments (studio-dev), not the real ones."
    static func testSlugLine(_ slug: String) -> String {
        "You are editing test assignments (\(slug)), not the real ones."
    }

    /// "No connection. This is the list as of 2:41 PM. Changes need the internet."
    static func offlineLine(asOf: Date?) -> String {
        guard let asOf else { return "No connection. Changes need the internet." }
        return "No connection. This is the list as of \(clockTime(asOf)). Changes need the internet."
    }

    /// "Updated 2:41 PM".
    static func updatedLine(_ at: Date) -> String {
        "Updated \(clockTime(at))"
    }

    /// "Saving as Paloma Reyes".
    static func savingAsLine(_ name: String) -> String {
        "Saving as \(name.isEmpty ? "an editor" : name)"
    }

    /// "Saved as Paloma Reyes. The admin portal shows it too."
    static func savedLine(_ name: String) -> String {
        name.isEmpty ? "Saved. The admin portal shows it too." : "Saved as \(name). The admin portal shows it too."
    }

    /// "3 of 6 tasks were assigned. The list shows what was saved." With
    /// `badgeRemoved`, the badge was taken off the editors list partway.
    static func partialLine(saved: Int, total: Int, assigning: Bool, badgeRemoved: Bool) -> String {
        let what = assigning ? "tasks were assigned" : "changes were saved"
        let why = badgeRemoved ? " before this badge was taken off the list" : ""
        return "\(saved) of \(total) \(what)\(why). The list shows what was saved."
    }

    /// "At least 3 of 6 changes were saved before the connection dropped.
    /// The list shows what was saved." The call that dropped may have been
    /// saved too, so the count is a floor.
    static func partialDroppedLine(saved: Int, total: Int) -> String {
        "At least \(saved) of \(total) changes were saved before the connection dropped. The list shows what was saved."
    }

    /// "3 changes not saved yet".
    static func unsavedLine(_ count: Int) -> String {
        count == 1 ? "1 change not saved yet" : "\(count) changes not saved yet"
    }

    /// "Discard 3 changes that are not saved?"
    static func discardQuestion(_ count: Int) -> String {
        count == 1 ? "Discard 1 change that is not saved?" : "Discard \(count) changes that are not saved?"
    }

    /// The line for waiting ticks dropped because their task changed in the portal.
    static func droppedMarksLine(_ count: Int) -> String {
        count == 1
            ? "A change you had waiting was dropped, because that task was changed in the admin portal."
            : "\(count) changes you had waiting were dropped, because those tasks were changed in the admin portal."
    }

    /// The line for a refusal that ends a save with nothing saved.
    static func refusalLine(_ reason: ShiftAdminReason) -> String {
        switch reason {
        case .forbidden: return forbiddenLine
        case .notEditor, .badgeRequired: return notEditorLine
        case .noManual: return noManualLine
        case .tooMany: return tooManyLine
        case .notFound: return notFoundLine
        case .changed: return changedOneTapLine
        case .badTask: return badTaskLine
        case .badEmployee: return badEmployeeLine
        case .badAssignment, .badRange: return badAssignmentLine
        case .unknown: return unexpectedSaveLine
        }
    }

    // MARK: Choices

    /// Part headings in "Pick from the manual".
    static let partLabels: [String: String] = [
        "opening": "Opening shift",
        "shift": "During the shift",
        "cleaning": "Maintenance",
        "weekly": "This week",
        "closing": "Closing shift",
    ]

    private static let shownToAll = "Shown to every coordinator on shift unless you set it for the opening or closing shift."

    /// The one line under a part heading.
    static let partHints: [String: String] = [
        "opening": "Only shown to the coordinator who opens.",
        "closing": "Only shown to the coordinator who closes.",
        "shift": shownToAll,
        "cleaning": shownToAll,
        "weekly": shownToAll,
    ]

    /// The "For" choices: "" is every shift.
    static let whenOptions: [(value: String, label: String)] = [
        ("", "Every shift"),
        ("opening", "Opening shift only"),
        ("closing", "Closing shift only"),
    ]

    /// The "Repeats" choices. Without a day (the Repeating tab) the first
    /// reads "Just one day".
    static func repeatChoices(hasDay: Bool) -> [(value: ShiftRepeat, label: String)] {
        [(.once, hasDay ? "Just this day" : "Just one day"), (.weekly, "Every week on"), (.daily, "Every day")]
    }

    /// The seven weekday boxes, Monday first.
    static let weekdayChoices: [(value: Int, short: String, long: String)] =
        weekdayNames.enumerated().map { ($0.offset + 1, String($0.element.prefix(3)), $0.element) }

    /// Why "For" is not shown for a manual opening or closing task.
    static func fixedWhenLine(_ part: String?) -> String? {
        switch part {
        case "opening": return "Only the coordinator who opens sees it, because it is an opening task."
        case "closing": return "Only the coordinator who closes sees it, because it is a closing task."
        default: return nil
        }
    }

    // MARK: Dates in words

    static let weekdayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "Monday" for a date, or "".
    static func weekdayName(_ date: String) -> String {
        let dow = isoWeekday(date)
        return dow > 0 ? weekdayNames[dow - 1] : ""
    }

    /// "Dec 8", or "".
    static func shortDate(_ date: String?) -> String {
        guard let date = cleanDate(date), let parts = dateParts(date) else { return "" }
        return "\(monthNames[parts.month - 1]) \(parts.day)"
    }

    /// "Mon, Dec 7"; the year is added when it is not today's year.
    static func shortDay(_ date: String, today: String = "") -> String {
        guard cleanDate(date) != nil else { return "" }
        return "\(weekdayName(date).prefix(3)), \(shortDate(date))\(yearSuffix(date, today: today))"
    }

    /// "Monday, Dec 7" for headings; the year is added when it is not today's year.
    static func longDay(_ date: String, today: String = "") -> String {
        guard cleanDate(date) != nil else { return "" }
        return "\(weekdayName(date)), \(shortDate(date))\(yearSuffix(date, today: today))"
    }

    private static func yearSuffix(_ date: String, today: String) -> String {
        guard cleanDate(today) != nil, today.prefix(4) != date.prefix(4) else { return "" }
        return ", \(date.prefix(4))"
    }

    /// "Dec 7 to 13", "Nov 30 to Dec 6", or "Dec 28, 2026 to Jan 3, 2027".
    static func weekLabel(_ dates: [String]) -> String {
        guard let first = dates.first, let last = dates.last,
              let a = dateParts(first), let b = dateParts(last) else { return "" }
        if a.year != b.year { return "\(shortDate(first)), \(a.year) to \(shortDate(last)), \(b.year)" }
        if a.month == b.month { return "\(shortDate(first)) to \(b.day)" }
        return "\(shortDate(first)) to \(shortDate(last))"
    }

    /// One cell of the week strip: "Today" or "Mon", and the day number.
    static func dayCell(_ date: String, today: String) -> (label: String, number: String, isToday: Bool) {
        let isToday = date == today
        let number = dateParts(date).map { String($0.day) } ?? ""
        return (isToday ? "Today" : String(weekdayName(date).prefix(3)), number, isToday)
    }

    /// "Assigned for Monday, Dec 7".
    static func dayHeading(_ date: String, today: String) -> String {
        "Assigned for \(longDay(date, today: today))"
    }

    /// "Only on Monday, Dec 7." under "Just this day".
    static func onceHint(_ date: String?, today: String) -> String? {
        guard let date = cleanDate(date) else { return nil }
        return "Only on \(longDay(date, today: today))."
    }

    /// "2:41 PM" in the studio's time zone.
    static func clockTime(_ at: Date) -> String {
        let parts = ShiftTasks.chicagoCalendar.dateComponents([.hour, .minute], from: at)
        let raw = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return ShiftTasks.displayTime(raw) ?? ""
    }

    /// "Monday, Wednesday and Friday".
    static func joinWords(_ words: [String]) -> String {
        guard words.count > 1 else { return words.first ?? "" }
        return words.dropLast().joined(separator: ", ") + " and " + (words.last ?? "")
    }

    static func lowerFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }

    // MARK: Rows in words

    /// The repeat in plain words: "This day only", "Every day", "Every
    /// weekday", "Every Monday, Wednesday and Friday", plus " from Dec 8"
    /// and " until Dec 20".
    static func describeRepeat(_ repeats: ShiftRepeat?, weekdays: [Int] = [], startsOn: String? = nil, endsOn: String? = nil) -> String {
        guard let repeats else { return "" }
        var base: String
        switch repeats {
        case .once:
            return "This day only"
        case .daily:
            base = "Every day"
        case .weekly:
            let days = Array(Set(weekdays.filter { (1...7).contains($0) })).sorted()
            if days.count == 7 { base = "Every day" }
            else if days == [1, 2, 3, 4, 5] { base = "Every weekday" }
            else { base = "Every " + joinWords(days.map { weekdayNames[$0 - 1] }) }
        }
        if cleanDate(startsOn) != nil { base += " from \(shortDate(startsOn))" }
        if cleanDate(endsOn) != nil { base += " until \(shortDate(endsOn))" }
        return base
    }

    static func describeRepeat(_ row: ShiftAssignment) -> String {
        describeRepeat(row.repeats, weekdays: row.weekdays, startsOn: row.startsOn, endsOn: row.endsOn)
    }

    /// "Opening shift", "Closing shift" or "Every shift".
    static func whoLabel(_ when: String?) -> String {
        switch when {
        case "opening": return "Opening shift"
        case "closing": return "Closing shift"
        default: return "Every shift"
        }
    }

    /// "For Ana Rivera" for a task for one coordinator, else "". The name is
    /// the row's `employee_name`, else the coordinators list's.
    static func forLabel(employeeID: String?, employeeName: String?, coordinators: [ShiftCoordinator]) -> String {
        guard let id = employeeID?.lowercased(), !id.isEmpty else { return "" }
        let name = (employeeName?.trimmed).flatMap { $0.isEmpty ? nil : $0 }
            ?? coordinators.first { $0.id == id }?.name.trimmed ?? ""
        return name.isEmpty ? "For one coordinator" : "For \(name)"
    }

    /// "Done, Ana R. 9:12 AM"; the weekday is added when the tick was on
    /// another day than `date`.
    static func doneLine(_ done: ShiftDone?, date: String) -> String {
        guard let done, !done.at.isEmpty else { return "" }
        let name = done.name?.trimmed ?? ""
        guard let at = done.atDate else { return name.isEmpty ? "Done" : "Done, \(name)" }
        var when = clockTime(at)
        if !date.isEmpty, ShiftTasks.chicagoDay(at) != date {
            when = "\(weekdayName(ShiftTasks.chicagoDay(at)).prefix(3)) \(when)"
        }
        return name.isEmpty ? "Done \(when)" : "Done, \(name) \(when)"
    }

    /// Who ticked it, else "Not done yet" today, "Not done" before, nothing ahead.
    static func doneText(_ done: ShiftDone?, date: String, today: String) -> String {
        if let done, !done.at.isEmpty { return doneLine(done, date: date) }
        guard cleanDate(date) != nil, cleanDate(today) != nil, date <= today else { return "" }
        return date == today ? "Not done yet" : "Not done"
    }

    /// "2 of 4 done so far today", "2 of 4 were done" before, "" ahead or empty.
    static func progressLine(_ items: [ShiftDayItem], date: String, today: String) -> String {
        guard !items.isEmpty, cleanDate(date) != nil, cleanDate(today) != nil, date <= today else { return "" }
        let done = items.filter { !($0.done?.at.isEmpty ?? true) }.count
        return date == today ? "\(done) of \(items.count) done so far today" : "\(done) of \(items.count) were done"
    }

    /// "1 task assigned", "4 tasks assigned", "Nothing assigned yet".
    static func countLine(_ count: Int) -> String {
        if count == 0 { return "Nothing assigned yet" }
        return count == 1 ? "1 task assigned" : "\(count) tasks assigned"
    }

    /// A row's second line, joined with " · ": time, which shift, who it is
    /// for, the repeat in words, the note, and the done state. `row` is the
    /// stored assignment (for the repeat's days and bounds).
    static func factsLine(item: ShiftDayItem?, row: ShiftAssignment?, date: String = "", today: String = "",
                          coordinators: [ShiftCoordinator] = []) -> String {
        let time = ShiftTasks.displayTime(item?.time ?? row?.atTime) ?? ""
        let when = item != nil ? item?.when : row?.shift
        let person = forLabel(employeeID: item != nil ? item?.employeeID : row?.employeeID,
                              employeeName: row?.employeeName, coordinators: coordinators)
        let repeatWords = row.map(describeRepeat) ?? describeRepeat(item?.repeats)
        let note = (item?.note ?? row?.note)?.trimmed ?? ""
        let done = item.map { doneText($0.done, date: date, today: today) } ?? ""
        return [time, whoLabel(when), person, repeatWords, note, done].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The room of a maintenance task (its group title), else "".
    static func roomOf(_ item: ShiftDayItem) -> String {
        guard item.part == "cleaning", let room = item.groupTitle?.trimmed else { return "" }
        return room
    }

    /// The task, plus " · room" for a maintenance task.
    static func rowTitle(_ item: ShiftDayItem) -> String {
        let room = roomOf(item)
        return room.isEmpty ? item.text : "\(item.text) · \(room)"
    }

    /// A row's words: its own text, the manual task's, or the gone line.
    static func title(of row: ShiftAssignment, library: ShiftLibraryIndex) -> String {
        if let taskID = row.taskID {
            return library[taskID]?.text ?? goneTaskTitle
        }
        return row.text?.trimmed ?? ""
    }

    // MARK: The Repeating tab

    /// One repeating row as the Repeating tab shows it.
    struct RepeatingItem: Equatable, Sendable, Identifiable {
        var row: ShiftAssignment
        var title: String
        /// The room of a maintenance task, else "".
        var room: String
        var when: String?
        var facts: String
        /// Skipped days from today on.
        var skips: [String]
        /// Its manual task is no longer in the manual.
        var gone: Bool
        var id: String { row.id }
    }

    struct RepeatingGroup: Equatable, Sendable, Identifiable {
        /// "Every day", "Every Monday and Friday".
        var label: String
        var items: [RepeatingItem]
        var id: String { label }
    }

    /// The repeating rows grouped by pattern: "Every day" first, then each
    /// weekly pattern in weekday order ("Every Monday and Friday").
    static func repeatingGroups(_ rows: [ShiftAssignment], library: ShiftLibraryIndex, today: String,
                                coordinators: [ShiftCoordinator]) -> [RepeatingGroup] {
        var groups: [String: RepeatingGroup] = [:]
        for row in rows where row.isRepeating {
            let days = Array(Set(row.weekdays)).sorted()
            let everyDay = row.repeats == .daily || days.count == 7
            let label = everyDay ? "Every day" : describeRepeat(.weekly, weekdays: days)
            let rank = everyDay ? "0" : "1-" + days.map(String.init).joined()
            let task = row.taskID.flatMap { library[$0] }
            let when = fixedWhen(task?.part) ?? row.shift
            let facts = [
                ShiftTasks.displayTime(row.atTime) ?? "",
                whoLabel(when),
                forLabel(employeeID: row.employeeID, employeeName: row.employeeName, coordinators: coordinators),
                describeRepeat(row),
                row.note?.trimmed ?? "",
            ].filter { !$0.isEmpty }.joined(separator: " · ")
            let item = RepeatingItem(
                row: row,
                title: title(of: row, library: library),
                room: task?.part == "cleaning" ? task?.groupTitle ?? "" : "",
                when: when,
                facts: facts,
                skips: row.skipDates.filter { today.isEmpty || $0 >= today }.sorted(),
                gone: row.taskID != nil && task == nil
            )
            groups[rank, default: RepeatingGroup(label: label, items: [])].items.append(item)
        }
        return groups.keys.sorted().compactMap { groups[$0] }
    }

    /// "Bring back Mon, Dec 7".
    static func bringBackLabel(_ date: String, today: String) -> String {
        "Bring back \(shortDay(date, today: today))"
    }

    // MARK: Recent changes

    /// One entry of the change log in words.
    struct HistoryRow: Equatable, Sendable, Identifiable {
        var id: Int64
        /// "Paloma Reyes added Refill the water station".
        var sentence: String
        /// "Today 2:41 PM", "Dec 6, 9:05 AM".
        var when: String
        /// "on the time clock iPad", "in the admin portal", "by the system".
        var place: String
    }

    static func historyRow(_ entry: ShiftHistoryEntry, today: String) -> HistoryRow {
        HistoryRow(id: entry.id, sentence: historySentence(entry, today: today),
                   when: historyWhen(entry.at, today: today), place: historyPlace(entry.via))
    }

    /// Who made a change: the badge holder or account name, "An admin
    /// account" for an email address, "An automatic update" for a script.
    static func historyWho(_ entry: ShiftHistoryEntry) -> String {
        let by = entry.by?.trimmed ?? ""
        if by.isEmpty { return entry.via == "system" ? "An automatic update" : "Someone" }
        if by.contains("@") { return "An admin account" }
        return by
    }

    static func historySentence(_ entry: ShiftHistoryEntry, today: String) -> String {
        let who = historyWho(entry)
        let title = entry.title.trimmed.isEmpty ? "a task" : entry.title.trimmed
        let days = joinWords(entry.dates.sorted().map { longDay($0, today: today) })
        switch entry.action {
        case "added": return "\(who) added \(title)"
        case "removed": return "\(who) removed \(title)"
        case "skipped": return days.isEmpty ? "\(who) took \(title) off one day" : "\(who) took \(title) off \(days)"
        case "unskipped": return days.isEmpty ? "\(who) put \(title) back on one day" : "\(who) put \(title) back on \(days)"
        default: return "\(who) changed \(title)"
        }
    }

    /// "Today 2:41 PM", else "Dec 6, 9:05 AM" (with the year when it is not today's).
    static func historyWhen(_ raw: String, today: String) -> String {
        guard let at = SupabaseDate.parse(raw) else { return "" }
        let day = ShiftTasks.chicagoDay(at)
        if day == today { return "Today \(clockTime(at))" }
        return "\(shortDate(day))\(yearSuffix(day, today: today)), \(clockTime(at))"
    }

    static func historyPlace(_ via: String) -> String {
        switch via {
        case "kiosk": return "on the time clock iPad"
        case "web": return "in the admin portal"
        case "system": return "by the system"
        default: return ""
        }
    }
}
