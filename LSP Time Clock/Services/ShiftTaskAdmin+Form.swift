import Foundation

// MARK: - The editor's form and what it saves
//
// The same rules as the website's `formFrom`, `switchRepeat`,
// `toggleWeekday`, `formProblems` and `formToAssignment`. Nothing saves
// while the lead is still in the form: the whole change goes out once,
// after the confirmation.

/// The editor's fields, as strings and arrays (never nil).
nonisolated struct ShiftAssignmentForm: Equatable, Sendable {
    var id: String? = nil
    /// A manual task (its words are fixed), or nil for the lead's own words.
    var taskID: String? = nil
    var text: String = ""
    /// "", "opening" or "closing".
    var shift: String = ""
    var repeats: ShiftRepeat = .once
    var onDate: String = ""
    var weekdays: [Int] = []
    var startsOn: String = ""
    var endsOn: String = ""
    var skipDates: [String] = []
    /// "HH:MM" or "".
    var atTime: String = ""
    var note: String = ""
    /// Lower case id, or "" for any coordinator.
    var employeeID: String = ""
}

/// What stops the form from saving, next to the field at fault.
nonisolated struct ShiftFormProblems: Equatable, Sendable {
    var text: String? = nil
    var note: String? = nil
    var weekdays: String? = nil
    var onDate: String? = nil
    var endsOn: String? = nil

    var isEmpty: Bool { [text, note, weekdays, onDate, endsOn].allSatisfy { $0 == nil } }
    var all: [String] { [text, note, weekdays, onDate, endsOn].compactMap { $0 } }
}

/// An assignment to save, holding only the fields its repeat uses.
nonisolated struct ShiftAssignmentDraft: Equatable, Sendable {
    var id: String? = nil
    var taskID: String? = nil
    var text: String? = nil
    var shift: String? = nil
    var repeats: ShiftRepeat = .once
    var onDate: String? = nil
    var weekdays: [Int]? = nil
    var startsOn: String? = nil
    var endsOn: String? = nil
    var skipDates: [String] = []
    var atTime: String? = nil
    var note: String? = nil
    var employeeID: String? = nil

    /// The keys `assign_save` accepts in `p_assignment`.
    static let saveKeys: Set<String> = [
        "id", "task_id", "text", "shift", "repeat", "on_date", "weekdays", "starts_on", "ends_on",
        "skip_dates", "at_time", "note", "employee_id", "if_updated_at",
    ]

    /// The keys `assign_override` reads in `p_assignment`.
    static let overrideKeys: Set<String> = ["task_id", "text", "shift", "at_time", "note", "employee_id", "if_updated_at"]

    /// `p_assignment` for `assign_save`. With an id, `if_updated_at` is
    /// always sent: the stamp exactly as it was read (null only when the
    /// row came without one).
    func savePayload(ifUpdatedAt: String?) -> [String: ShiftJSON] {
        var out: [String: ShiftJSON] = [
            "task_id": .optional(taskID),
            "text": .optional(taskID == nil ? text : nil),
            "shift": .optional(shift),
            "repeat": .string(repeats.rawValue),
            "on_date": .optional(repeats == .once ? onDate : nil),
            "weekdays": repeats == .weekly ? .array((weekdays ?? []).map { .int($0) }) : .null,
            "starts_on": .optional(repeats == .once ? nil : startsOn),
            "ends_on": .optional(repeats == .once ? nil : endsOn),
            "skip_dates": .array((repeats == .once ? [] : skipDates).map { .string($0) }),
            "at_time": .optional(atTime),
            "note": .optional(note),
            "employee_id": .optional(employeeID),
        ]
        if let id {
            out["id"] = .string(id)
            out["if_updated_at"] = .optional(ifUpdatedAt)
        }
        return out
    }

    /// `p_assignment` for `assign_override`: the new one-day row's fields,
    /// and the repeating row's stamp.
    func overridePayload(ifUpdatedAt: String?) -> [String: ShiftJSON] {
        [
            "task_id": .optional(taskID),
            "text": .optional(taskID == nil ? text : nil),
            "shift": .optional(shift),
            "at_time": .optional(atTime),
            "note": .optional(note),
            "employee_id": .optional(employeeID),
            "if_updated_at": .optional(ifUpdatedAt),
        ]
    }

    /// The same task with another schedule: `once` on `date`, or repeating.
    func rescheduled(_ repeats: ShiftRepeat, onDate date: String? = nil, weekdays: [Int]? = nil,
                     startsOn: String? = nil, endsOn: String? = nil) -> ShiftAssignmentDraft {
        var next = self
        next.repeats = repeats
        next.onDate = repeats == .once ? date : nil
        next.weekdays = repeats == .weekly ? weekdays : nil
        next.startsOn = repeats == .once ? nil : startsOn
        next.endsOn = repeats == .once ? nil : endsOn
        next.skipDates = repeats == .once ? [] : skipDates
        return next
    }

    /// The schedule part (repeat, day, weekdays, From, Until).
    var schedule: [String?] {
        [repeats.rawValue, onDate, weekdays.map { $0.map(String.init).joined(separator: ",") }, startsOn, endsOn]
    }
}

nonisolated extension ShiftAdmin {

    /// The editor's fields from a stored row.
    static func formFrom(_ row: ShiftAssignment) -> ShiftAssignmentForm {
        ShiftAssignmentForm(
            id: row.id,
            taskID: row.taskID,
            text: row.taskID == nil ? row.text ?? "" : "",
            shift: ShiftAdminDecode.shiftValue(row.shift) ?? "",
            repeats: row.repeats,
            onDate: cleanDate(row.onDate) ?? "",
            weekdays: row.weekdays,
            startsOn: cleanDate(row.startsOn) ?? "",
            endsOn: cleanDate(row.endsOn) ?? "",
            skipDates: row.skipDates,
            atTime: row.atTime.map { String($0.prefix(5)) } ?? "",
            note: row.note ?? "",
            employeeID: row.employeeID?.lowercased() ?? ""
        )
    }

    /// A new "Just this day" task on `date`: a manual task, or own words.
    static func newForm(date: String, taskID: String? = nil) -> ShiftAssignmentForm {
        ShiftAssignmentForm(taskID: taskID, repeats: .once, onDate: date)
    }

    /// The form after picking another repeat. "Just this day" keeps the day
    /// being looked at; "Every week on" starts with that day's weekday when
    /// no day is ticked yet.
    static func switchRepeat(_ form: ShiftAssignmentForm, to repeats: ShiftRepeat, date: String?) -> ShiftAssignmentForm {
        var next = form
        next.repeats = repeats
        if repeats == .once { next.onDate = cleanDate(date) ?? form.onDate }
        if repeats == .weekly && form.weekdays.isEmpty {
            let dow = isoWeekday(date ?? form.onDate)
            next.weekdays = dow > 0 ? [dow] : []
        }
        return next
    }

    /// Ticks or unticks one weekday box.
    static func toggleWeekday(_ form: ShiftAssignmentForm, day: Int, on: Bool) -> ShiftAssignmentForm {
        var set = Set(form.weekdays)
        if on { set.insert(day) } else { set.remove(day) }
        var next = form
        next.weekdays = set.sorted()
        return next
    }

    /// Characters as the server counts them (Postgres `char_length`, one
    /// per Unicode code point), not as `String.count` does (one per
    /// grapheme cluster, so an emoji with a skin tone counts as one).
    static func charLength(_ text: String) -> Int { text.unicodeScalars.count }

    /// What stops the form from saving.
    static func formProblems(_ form: ShiftAssignmentForm) -> ShiftFormProblems {
        var out = ShiftFormProblems()
        if form.taskID == nil {
            let text = form.text.trimmed
            if text.isEmpty { out.text = "Write the task." }
            else if charLength(text) > textLimit { out.text = "Keep the task under \(textLimit) characters. It has \(charLength(text))." }
        }
        let note = form.note.trimmed
        if charLength(note) > noteLimit { out.note = "Keep the note to \(noteLimit) characters. It has \(charLength(note))." }
        if form.repeats == .weekly && form.weekdays.isEmpty { out.weekdays = "Tick at least one day of the week." }
        if form.repeats == .once && cleanDate(form.onDate) == nil { out.onDate = "This task needs a day." }
        if form.repeats != .once, !form.startsOn.isEmpty, !form.endsOn.isEmpty, form.endsOn < form.startsOn {
            out.endsOn = "Until must be on or after From."
        }
        return out
    }

    /// The assignment to save from the form (only the fields its repeat uses).
    static func formToAssignment(_ form: ShiftAssignmentForm) -> ShiftAssignmentDraft {
        let repeating = form.repeats != .once
        let note = form.note.trimmed
        return ShiftAssignmentDraft(
            id: form.id,
            taskID: form.taskID,
            text: form.taskID == nil ? form.text.trimmed : nil,
            shift: form.shift.isEmpty ? nil : form.shift,
            repeats: form.repeats,
            onDate: form.repeats == .once ? (form.onDate.isEmpty ? nil : form.onDate) : nil,
            weekdays: form.repeats == .weekly ? form.weekdays : nil,
            startsOn: repeating && !form.startsOn.isEmpty ? form.startsOn : nil,
            endsOn: repeating && !form.endsOn.isEmpty ? form.endsOn : nil,
            skipDates: repeating ? form.skipDates : [],
            atTime: form.atTime.isEmpty ? nil : form.atTime,
            note: note.isEmpty ? nil : note,
            employeeID: form.employeeID.isEmpty ? nil : form.employeeID
        )
    }

    /// The draft a stored row would save as unchanged.
    static func draftFrom(_ row: ShiftAssignment) -> ShiftAssignmentDraft {
        formToAssignment(formFrom(row))
    }

    /// "Who" choices: any coordinator, then the server's coordinators, then
    /// the current person when they are no longer listed.
    static func whoOptions(_ coordinators: [ShiftCoordinator], current: String, currentName: String?) -> [(id: String, name: String)] {
        var out: [(id: String, name: String)] = [("", anyCoordinator)]
        out += coordinators.map { ($0.id, $0.name) }
        if !current.isEmpty && !coordinators.contains(where: { $0.id == current }) {
            let name = currentName?.trimmed ?? ""
            out.append((current, name.isEmpty ? goneCoordinator : name))
        }
        return out
    }
}
