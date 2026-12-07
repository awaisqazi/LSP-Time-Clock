import Foundation

// MARK: - The change planner
//
// Turns "what the lead did" and the "Apply to" answer into the
// confirmation's wording and the ordered list of server calls, following
// the spec's "Just this day or every day" table (the website session's
// mapping in the README's "Kiosk admin"). D is the day being looked at.
//
// | From day D                        | Just D                        | Every day                          |
// | Adds a task                       | save once on D                | save daily (or weekly on D's day)  |
// | Changes a one-day task            | save with id and stamp        | the same save, daily or weekly     |
// | Changes time, shift, person, note | override(id, D, fields)       | save with id and stamp             |
// |   or words of a repeating task    |                               |                                    |
// | Removes a one-day task            | delete                        | not offered                        |
// | Removes a repeating task          | skip(id, D, true)             | delete                             |
// | Brings a skipped task back        | skip(id, D, false)            | not offered                        |
// | All on a manual group             | one once save per task        | one daily save per task            |
// | None on a manual group            | one-day rows deleted,         | every row deleted                  |
// |                                   | repeating rows skipped on D   |                                    |
//
// A change to when a task repeats applies to every day it repeats, so no
// question is asked. When D is after today a new repeating task starts on D.

/// An answer to "Apply to".
nonisolated enum ShiftApplyChoice: String, CaseIterable, Equatable, Sendable {
    case justThisDay
    case everyWeekday
    case everyDay
    case everyDayItRepeats
}

/// One large "Apply to" button.
nonisolated struct ShiftApplyOption: Equatable, Sendable, Identifiable {
    var choice: ShiftApplyChoice
    /// "Just Monday, Dec 7", "Every Monday", "Every day",
    /// "Every day it repeats (every Monday and Friday)".
    var label: String
    var id: String { choice.rawValue }
}

/// One server call of a save.
nonisolated enum ShiftBackendCall: Equatable, Sendable {
    case save(payload: [String: ShiftJSON])
    case delete(id: String)
    case skip(id: String, date: String, skip: Bool)
    case override(id: String, date: String, payload: [String: ShiftJSON])

    /// A save that creates a row (no id).
    var isCreate: Bool {
        if case .save(let payload) = self { return payload["id"] == nil }
        return false
    }

    /// The existing row the call touches, if any.
    var rowID: String? {
        switch self {
        case .save(let payload): return payload["id"]?.stringValue
        case .delete(let id), .skip(let id, _, _), .override(let id, _, _): return id
        }
    }
}

/// What the lead did.
nonisolated enum ShiftLeadAction: Equatable, Sendable {
    /// A new task from the editor ("Add your own task").
    case add(ShiftAssignmentDraft)
    /// The editor's Review change on an existing row (Edit, Options).
    case edit(original: ShiftAssignment, draft: ShiftAssignmentDraft)
    /// The editor's Remove.
    case remove(ShiftAssignment)
    /// "Remove every day" on a skipped task, or Remove on a task no longer
    /// in the manual.
    case removeEveryDay([ShiftAssignment])
    /// "Undo" on a skipped task, or "Bring back" in the Repeating tab.
    case bringBack([ShiftAssignment], date: String)
    /// The collected ticks of "Pick from the manual": manual task ids to
    /// add to D and to take off D.
    case ticks(adds: [String], removes: [String])
}

/// What the planner needs to know about the screen.
nonisolated struct ShiftPlanContext: Sendable {
    /// D, the day being looked at; nil in the Repeating tab.
    var date: String?
    var today: String
    /// D's items, in the server's order.
    var items: [ShiftDayItem] = []
    var assignments: [ShiftAssignment] = []
    var library: ShiftLibraryIndex = ShiftLibraryIndex()
    var coordinators: [ShiftCoordinator] = []
}

/// The confirmation's content and the calls behind each answer.
nonisolated struct ShiftChangePlan: Equatable, Sendable {
    /// What will change, in plain words. The first line is the headline.
    var summary: [String]
    /// "Apply to" options; empty when no question is asked.
    var options: [ShiftApplyOption] = []
    /// The sentence shown instead of the question.
    var sentence: String? = nil
    /// A repeating task already ticked on D, changed for that day only.
    var alreadyTicked = false
    /// Rows a call may delete, with the `updated_at` the lead saw ("" for
    /// none): checked against a fresh read just before the remove.
    var deleteStamps: [String: String] = [:]
    var fixedCalls: [ShiftBackendCall] = []
    var choiceCalls: [ShiftApplyChoice: [ShiftBackendCall]] = [:]

    var asksQuestion: Bool { !options.isEmpty }

    /// The calls for an answer, in order. Empty when a question is asked
    /// and `choice` is not one of its options.
    func calls(for choice: ShiftApplyChoice?) -> [ShiftBackendCall] {
        guard asksQuestion else { return fixedCalls }
        guard let choice, options.contains(where: { $0.choice == choice }) else { return [] }
        return choiceCalls[choice] ?? []
    }

    /// The line under the question for an answer, if any.
    func note(for choice: ShiftApplyChoice?) -> String? {
        alreadyTicked && choice == .justThisDay ? ShiftAdmin.alreadyTickedLine : nil
    }

    /// Every call of the answer creates a task, so a partial save says
    /// "tasks were assigned".
    func isAssigning(_ choice: ShiftApplyChoice?) -> Bool {
        let calls = calls(for: choice)
        return !calls.isEmpty && calls.allSatisfy(\.isCreate)
    }
}

nonisolated extension ShiftAdmin {

    static func plan(_ action: ShiftLeadAction, context: ShiftPlanContext) -> ShiftChangePlan {
        switch action {
        case .add(let draft): return planAdd(draft, context)
        case .edit(let original, let draft): return planEdit(original, draft, context)
        case .remove(let row): return planRemove(row, context)
        case .removeEveryDay(let rows):
            return ShiftChangePlan(
                summary: unique(rows.map { "Remove \(title(of: $0, library: context.library))" }),
                sentence: everyDaySentence,
                deleteStamps: stamps(rows),
                fixedCalls: rows.map { .delete(id: $0.id) }
            )
        case .bringBack(let rows, let date):
            return ShiftChangePlan(
                summary: unique(rows.map { "Bring back \(title(of: $0, library: context.library))" }),
                sentence: "This brings it back for \(longDay(date, today: context.today)) only.",
                fixedCalls: rows.map { .skip(id: $0.id, date: date, skip: false) }
            )
        case .ticks(let adds, let removes): return planTicks(adds: adds, removes: removes, context)
        }
    }

    static let everyDaySentence = "This applies to every day it repeats."

    // MARK: Rows of the table

    private static func planAdd(_ draft: ShiftAssignmentDraft, _ c: ShiftPlanContext) -> ShiftChangePlan {
        var draft = draft
        draft.id = nil
        let day = c.date ?? draft.onDate ?? c.today
        let summary = ["Add \(words(draft, c.library))\(atTime(draft.atTime))"]
        guard draft.repeats == .once else {
            if draft.startsOn == nil, c.date != nil, day > c.today { draft.startsOn = day }
            return ShiftChangePlan(summary: summary, sentence: repeatsSentence(draft),
                                   fixedCalls: [.save(payload: draft.savePayload(ifUpdatedAt: nil))])
        }
        let once = draft.rescheduled(.once, onDate: day)
        return ShiftChangePlan(
            summary: summary,
            options: newTaskOptions(day, c.today),
            choiceCalls: [
                .justThisDay: [.save(payload: once.savePayload(ifUpdatedAt: nil))],
                .everyWeekday: [.save(payload: startingFrom(draft, .weekly, day, c.today).savePayload(ifUpdatedAt: nil))],
                .everyDay: [.save(payload: startingFrom(draft, .daily, day, c.today).savePayload(ifUpdatedAt: nil))],
            ]
        )
    }

    private static func planEdit(_ original: ShiftAssignment, _ draft: ShiftAssignmentDraft, _ c: ShiftPlanContext) -> ShiftChangePlan {
        var draft = draft
        draft.id = original.id
        let stamp = original.updatedAt
        let summary = ["Change \(title(of: original, library: c.library))"]
            + changeLines(original, draft, c)
        let scheduleChanged = draftFrom(original).schedule != draft.schedule

        if original.repeats == .once {
            let day = c.date ?? original.onDate ?? c.today
            guard draft.repeats == .once else {
                if draft.startsOn == nil, day > c.today { draft.startsOn = day }
                return ShiftChangePlan(summary: summary, sentence: repeatsSentence(draft),
                                       fixedCalls: [.save(payload: draft.savePayload(ifUpdatedAt: stamp))])
            }
            let once = draft.rescheduled(.once, onDate: draft.onDate ?? day)
            return ShiftChangePlan(
                summary: summary,
                options: newTaskOptions(day, c.today),
                choiceCalls: [
                    .justThisDay: [.save(payload: once.savePayload(ifUpdatedAt: stamp))],
                    .everyWeekday: [.save(payload: startingFrom(draft, .weekly, day, c.today).savePayload(ifUpdatedAt: stamp))],
                    .everyDay: [.save(payload: startingFrom(draft, .daily, day, c.today).savePayload(ifUpdatedAt: stamp))],
                ]
            )
        }

        let save = ShiftBackendCall.save(payload: draft.savePayload(ifUpdatedAt: stamp))
        if scheduleChanged {
            let sentence = draft.repeats == .once
                ? "This applies to \(longDay(draft.onDate ?? c.today, today: c.today)) only."
                : repeatsSentence(draft)
            return ShiftChangePlan(summary: summary, sentence: sentence, fixedCalls: [save])
        }
        guard let day = c.date, appliesOn(original, day) else {
            return ShiftChangePlan(summary: summary, sentence: everyDaySentence, fixedCalls: [save])
        }
        let ticked = c.items.first { $0.key == original.id }?.done != nil
        return ShiftChangePlan(
            summary: summary,
            options: repeatingOptions(original, day, c.today),
            alreadyTicked: ticked,
            choiceCalls: [
                .justThisDay: [.override(id: original.id, date: day, payload: draft.overridePayload(ifUpdatedAt: stamp))],
                .everyDayItRepeats: [save],
            ]
        )
    }

    private static func planRemove(_ row: ShiftAssignment, _ c: ShiftPlanContext) -> ShiftChangePlan {
        let summary = ["Remove \(title(of: row, library: c.library))"]
        if row.repeats == .once {
            let day = row.onDate ?? c.date ?? c.today
            return ShiftChangePlan(summary: summary, sentence: "This applies to \(longDay(day, today: c.today)) only.",
                                   deleteStamps: stamps([row]), fixedCalls: [.delete(id: row.id)])
        }
        guard let day = c.date, appliesOn(row, day) else {
            return ShiftChangePlan(summary: summary, sentence: everyDaySentence,
                                   deleteStamps: stamps([row]), fixedCalls: [.delete(id: row.id)])
        }
        return ShiftChangePlan(
            summary: summary,
            options: repeatingOptions(row, day, c.today),
            deleteStamps: stamps([row]),
            choiceCalls: [
                .justThisDay: [.skip(id: row.id, date: day, skip: true)],
                .everyDayItRepeats: [.delete(id: row.id)],
            ]
        )
    }

    private static func planTicks(adds: [String], removes: [String], _ c: ShiftPlanContext) -> ShiftChangePlan {
        let day = c.date ?? c.today
        let ticked = tickedOn(c.items)
        let removeRows: [(task: String, rows: [ShiftAssignment])] = removes.map { task in
            (task, (ticked[task] ?? []).compactMap { item in c.assignments.first { $0.id == item.key } })
        }
        var just: [ShiftBackendCall] = []
        var everyDay: [ShiftBackendCall] = []
        for task in adds {
            let draft = ShiftAssignmentDraft(taskID: task, repeats: .once, onDate: day)
            just.append(.save(payload: draft.savePayload(ifUpdatedAt: nil)))
            everyDay.append(.save(payload: startingFrom(draft, .daily, day, c.today).savePayload(ifUpdatedAt: nil)))
        }
        for (_, rows) in removeRows {
            for row in rows {
                just.append(row.repeats == .once ? .delete(id: row.id) : .skip(id: row.id, date: day, skip: true))
                everyDay.append(.delete(id: row.id))
            }
        }
        let name = { (task: String) in c.library[task]?.text ?? goneTaskTitle }
        var summary = [ticksHeadline(adds: adds, removes: removes, c.library)]
        if adds.count + removes.count > 1 {
            summary += adds.map { "Add \(name($0))" } + removes.map { "Remove \(name($0))" }
        }
        return ShiftChangePlan(
            summary: summary,
            options: [
                ShiftApplyOption(choice: .justThisDay, label: "Just \(longDay(day, today: c.today))"),
                ShiftApplyOption(choice: .everyDay, label: "Every day"),
            ],
            deleteStamps: stamps(removeRows.flatMap(\.rows)),
            choiceCalls: [.justThisDay: just, .everyDay: everyDay]
        )
    }

    // MARK: Pieces

    private static func newTaskOptions(_ day: String, _ today: String) -> [ShiftApplyOption] {
        [
            ShiftApplyOption(choice: .justThisDay, label: "Just \(longDay(day, today: today))"),
            ShiftApplyOption(choice: .everyWeekday, label: "Every \(weekdayName(day))"),
            ShiftApplyOption(choice: .everyDay, label: "Every day"),
        ]
    }

    private static func repeatingOptions(_ row: ShiftAssignment, _ day: String, _ today: String) -> [ShiftApplyOption] {
        let pattern = describeRepeat(row)
        let label = pattern == "Every day" ? "Every day it repeats" : "Every day it repeats (\(lowerFirst(pattern)))"
        return [
            ShiftApplyOption(choice: .justThisDay, label: "Just \(longDay(day, today: today))"),
            ShiftApplyOption(choice: .everyDayItRepeats, label: label),
        ]
    }

    /// The draft as a new repeating task: daily, or weekly on D's weekday,
    /// starting on D when D is after today.
    private static func startingFrom(_ draft: ShiftAssignmentDraft, _ repeats: ShiftRepeat, _ day: String,
                                     _ today: String) -> ShiftAssignmentDraft {
        let weekdays = repeats == .weekly ? [isoWeekday(day)] : nil
        return draft.rescheduled(repeats, weekdays: weekdays, startsOn: day > today ? day : nil, endsOn: nil)
    }

    /// "Repeats every Monday and Friday."
    static func repeatsSentence(_ draft: ShiftAssignmentDraft) -> String {
        let words = describeRepeat(draft.repeats, weekdays: draft.weekdays ?? [], startsOn: draft.startsOn, endsOn: draft.endsOn)
        return "Repeats \(lowerFirst(words))."
    }

    private static func words(_ draft: ShiftAssignmentDraft, _ library: ShiftLibraryIndex) -> String {
        if let taskID = draft.taskID { return library[taskID]?.text ?? goneTaskTitle }
        return draft.text?.trimmed ?? ""
    }

    private static func atTime(_ raw: String?) -> String {
        ShiftTasks.displayTime(raw).map { " at \($0)" } ?? ""
    }

    private static func stamps(_ rows: [ShiftAssignment]) -> [String: String] {
        Dictionary(rows.map { ($0.id, $0.updatedAt ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    private static func unique(_ lines: [String]) -> [String] {
        var seen: Set<String> = []
        return lines.filter { seen.insert($0).inserted }
    }

    private static func ticksHeadline(adds: [String], removes: [String], _ library: ShiftLibraryIndex) -> String {
        let name = { (task: String) in library[task]?.text ?? goneTaskTitle }
        let tasks = { (n: Int) in n == 1 ? "1 task" : "\(n) tasks" }
        if removes.isEmpty {
            if adds.count == 1 { return "Add \(name(adds[0]))" }
            let groups = Set(adds.map { library[$0]?.groupID ?? "" })
            if groups.count == 1, let first = adds.first, let group = library[first]?.groupTitle.trimmed, !group.isEmpty {
                return "Assign \(adds.count) tasks from \(group)"
            }
            return "Assign \(adds.count) tasks"
        }
        if adds.isEmpty {
            return removes.count == 1 ? "Remove \(name(removes[0]))" : "Remove \(removes.count) tasks"
        }
        return "Add \(tasks(adds.count)), remove \(removes.count)"
    }

    /// One line per field an edit changes, old to new.
    private static func changeLines(_ original: ShiftAssignment, _ draft: ShiftAssignmentDraft, _ c: ShiftPlanContext) -> [String] {
        var out: [String] = []
        let before = draftFrom(original)
        if original.taskID == nil, before.text != draft.text {
            out.append("Task: \(before.text ?? ""), now \(draft.text ?? "")")
        }
        let fixed = original.taskID.flatMap { c.library[$0] }.flatMap { fixedWhen($0.part) }
        if fixed == nil, before.shift != draft.shift {
            out.append("Shift: \(lowerFirst(whoLabel(before.shift))), now \(lowerFirst(whoLabel(draft.shift)))")
        }
        if before.schedule != draft.schedule {
            out.append("Repeats: \(scheduleWords(before, c.today)), now \(scheduleWords(draft, c.today))")
        }
        if before.atTime != draft.atTime {
            out.append("Time: \(ShiftTasks.displayTime(before.atTime) ?? "no time"), now \(ShiftTasks.displayTime(draft.atTime) ?? "no time")")
        }
        if before.employeeID != draft.employeeID {
            func person(_ id: String?) -> String {
                guard let id else { return "any coordinator" }
                if id == original.employeeID, let name = original.employeeName?.trimmed, !name.isEmpty { return name }
                return c.coordinators.first { $0.id == id }?.name ?? "one coordinator"
            }
            out.append("For: \(person(before.employeeID)), now \(person(draft.employeeID))")
        }
        if before.note != draft.note {
            out.append(before.note == nil ? "Note: added" : draft.note == nil ? "Note: removed" : "Note: changed")
        }
        return out
    }

    private static func scheduleWords(_ draft: ShiftAssignmentDraft, _ today: String) -> String {
        if draft.repeats == .once {
            let day = shortDay(draft.onDate ?? "", today: today)
            return day.isEmpty ? "one day" : "only on \(day)"
        }
        return lowerFirst(describeRepeat(draft.repeats, weekdays: draft.weekdays ?? [], startsOn: draft.startsOn, endsOn: draft.endsOn))
    }
}
