import Foundation

// MARK: - Shift Tasks editor: what each card shows
//
// Read-only shapes built from the model's state, so the views only lay
// them out. See the doc block at the top of `ShiftTaskAdminModel.swift`.

extension ShiftTaskAdminModel {

    /// One day button of the week strip.
    struct DayCell: Equatable, Identifiable {
        /// The date, "YYYY-MM-DD".
        var id: String
        /// "Today" or "Mon".
        var label: String
        /// "7".
        var number: String
        /// Tasks assigned that day; nil while the week is not loaded.
        var count: Int?
        var isToday: Bool
        var isSelected: Bool
    }

    /// One row of the day's list.
    struct DayRow: Equatable, Identifiable {
        /// The assignment id: pass it to `openEdit(_:)`.
        var id: String
        /// The task, plus " · room" for a maintenance task.
        var title: String
        /// Time, shift, person, repeat, note and done, joined with " · ".
        var facts: String
        var isDone: Bool
    }

    /// "Opening shift", "Every shift" or "Closing shift", with its rows.
    struct DaySection: Equatable, Identifiable {
        var id: String
        var title: String
        var rows: [DayRow]
    }

    /// One task of "Pick from the manual".
    struct LibraryTaskRow: Equatable, Identifiable {
        /// The manual task id.
        var id: String
        var text: String
        /// The checkbox, counting the waiting mark.
        var isChecked: Bool
        /// "will be added" or "will be removed", not saved yet.
        var mark: TickMark?
        /// "assigned 2 times".
        var timesLine: String?
        /// "Done, Ana R. 9:12 AM".
        var doneLine: String?
        /// "Options" opens the editor on its first row of the day.
        var showsOptions: Bool
        /// "Skipped for this day only." with Undo and Remove every day.
        var isSkipped: Bool
    }

    struct LibraryGroupRow: Equatable, Identifiable {
        /// Pass to `setGroup(_:on:)`.
        var id: String
        var title: String
        /// "2 of 5".
        var countLine: String
        var canAll: Bool
        var canNone: Bool
        var tasks: [LibraryTaskRow]
    }

    /// Consecutive groups of one part under one heading.
    struct LibraryPart: Equatable, Identifiable {
        var id: String
        /// "Opening shift", "During the shift", "Maintenance", "This week", "Closing shift".
        var label: String
        var hint: String?
        var groups: [LibraryGroupRow]
    }

    var dayCells: [DayCell] {
        weekDates.map { date in
            let cell = ShiftAdmin.dayCell(date, today: today)
            let count = list != nil && listWeek.contains(date) ? list?.days[date]?.count ?? 0 : nil
            return DayCell(id: date, label: cell.label, number: cell.number, count: count,
                           isToday: cell.isToday, isSelected: date == selectedDate)
        }
    }

    var daySections: [DaySection] {
        let items = dayItems
        let sections: [(id: String, title: String, when: String?)] = [
            ("opening", "Opening shift", "opening"), ("every", "Every shift", nil), ("closing", "Closing shift", "closing"),
        ]
        return sections.compactMap { section in
            let rows = items.filter { $0.when == section.when }.map { item in
                DayRow(id: item.key, title: ShiftAdmin.rowTitle(item),
                       facts: ShiftAdmin.factsLine(item: item, row: list?.row(item.key), date: selectedDate,
                                                   today: today, coordinators: coordinators),
                       isDone: item.done != nil)
            }
            return rows.isEmpty ? nil : DaySection(id: section.id, title: section.title, rows: rows)
        }
    }

    var libraryParts: [LibraryPart] {
        let ticked = ShiftAdmin.tickedOn(dayItems)
        let editable = canEditDay
        var parts: [LibraryPart] = []
        for group in library {
            let tasks = group.tasks.map { task -> LibraryTaskRow in
                let items = ticked[task.id] ?? []
                let mark = marksDate == selectedDate ? marks[task.id]?.kind : nil
                let checked = mark == .add || (mark == nil && !items.isEmpty)
                let done = items.first { $0.done != nil }?.done
                return LibraryTaskRow(
                    id: task.id,
                    text: task.text,
                    isChecked: checked,
                    mark: mark,
                    timesLine: items.count > 1 ? "assigned \(items.count) times" : nil,
                    doneLine: done.map { ShiftAdmin.doneLine($0, date: selectedDate) },
                    showsOptions: editable && !items.isEmpty && mark == nil,
                    isSkipped: items.isEmpty && !ShiftAdmin.skippedOn(assignments, taskID: task.id, date: selectedDate).isEmpty
                )
            }
            let on = tasks.filter(\.isChecked).count
            let row = LibraryGroupRow(id: group.id, title: group.title, countLine: "\(on) of \(tasks.count)",
                                      canAll: editable && on < tasks.count, canNone: editable && on > 0, tasks: tasks)
            if let last = parts.last, last.id.hasSuffix(":\(group.part)") {
                parts[parts.count - 1].groups.append(row)
            } else {
                parts.append(LibraryPart(id: "\(parts.count):\(group.part)",
                                         label: ShiftAdmin.partLabels[group.part] ?? group.title,
                                         hint: ShiftAdmin.partHints[group.part], groups: [row]))
            }
        }
        return parts
    }

    var repeatingGroups: [ShiftAdmin.RepeatingGroup] {
        ShiftAdmin.repeatingGroups(assignments, library: libraryIndex, today: today, coordinators: coordinators)
    }

    /// "Repeating tasks (4)".
    var repeatingTabTitle: String {
        "Repeating tasks (\(assignments.filter(\.isRepeating).count))"
    }

    var historyRows: [ShiftAdmin.HistoryRow] {
        historyEntries.map { ShiftAdmin.historyRow($0, today: today) }
    }
}
