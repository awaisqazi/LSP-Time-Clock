import Foundation

// MARK: - What the idle screen and the clock-in screen list
//
// Pure, SwiftUI-free shapes built from a `ShiftPlan`, so the self-test can
// check grouping, counts and order directly.

/// The three groups a task falls in, from its `when`.
nonisolated enum ShiftTaskGroup: String, CaseIterable, Equatable, Sendable {
    case opening
    case shift
    case closing

    init(_ task: ShiftTask) {
        self = switch task.when {
        case "opening": .opening
        case "closing": .closing
        default: .shift
        }
    }

    var title: String {
        switch self {
        case .opening: "Opening"
        case .shift: "Every shift"
        case .closing: "Closing"
        }
    }
}

/// One task with who did it, when it is done.
nonisolated struct ShiftTaskRow: Equatable, Identifiable, Sendable {
    var task: ShiftTask
    var done: ShiftTaskDone?

    var id: String { task.key }
    var isDone: Bool { done != nil }
}

nonisolated struct ShiftTaskSection: Equatable, Identifiable, Sendable {
    var group: ShiftTaskGroup
    var rows: [ShiftTaskRow]

    var id: String { group.rawValue }
}

/// Today's shared tasks (for anyone) for the idle panel and the full list:
/// plan order inside each group, groups Opening, Every shift, Closing, empty
/// groups dropped. Personal tasks are left out.
nonisolated struct ShiftTasksOverview: Equatable, Sendable {
    var sections: [ShiftTaskSection]

    init(plan: ShiftPlan) {
        let done = ShiftTasks.doneToday(plan: plan)
        let shared = plan.assigned.filter { $0.employeeID == nil }
        sections = ShiftTaskGroup.allCases.compactMap { group in
            let rows = shared
                .filter { ShiftTaskGroup($0) == group }
                .map { ShiftTaskRow(task: $0, done: done[$0.key]) }
            return rows.isEmpty ? nil : ShiftTaskSection(group: group, rows: rows)
        }
    }

    var rows: [ShiftTaskRow] { sections.flatMap(\.rows) }
    var total: Int { rows.count }
    var doneCount: Int { rows.filter(\.isDone).count }
    var openCount: Int { total - doneCount }
    var isEmpty: Bool { sections.isEmpty }

    /// The first open rows, in group order.
    func nextOpen(limit: Int) -> [ShiftTaskRow] {
        Array(rows.filter { !$0.isDone }.prefix(max(0, limit)))
    }

    /// "4 of 12 done today".
    var progressLine: String { "\(doneCount) of \(total) done today" }

    /// The overview of a plan that can be shown today, or nil (no plan, an
    /// old plan, or nothing shared assigned).
    static func usable(_ plan: ShiftPlan?, now: Date = Date()) -> ShiftTasksOverview? {
        guard let plan, ShiftTasks.isUsable(plan, now: now) else { return nil }
        let overview = ShiftTasksOverview(plan: plan)
        return overview.isEmpty ? nil : overview
    }
}

/// A coordinator's own list at clock-in: tasks for anyone plus their own
/// personal tasks. Opening rows only when this shift opens; closing rows
/// always (the screen shows them under "If you are closing").
nonisolated struct ShiftTasksClockIn: Equatable, Sendable {
    var opening: [ShiftTaskRow]
    var shift: [ShiftTaskRow]
    var closing: [ShiftTaskRow]

    init(plan: ShiftPlan, punchID: UUID, employeeID: UUID?, opened: Bool) {
        let done = ShiftTasks.doneBy(plan: plan, punchID: punchID)
        let mine = plan.assigned.filter { $0.employeeID == nil || $0.employeeID == employeeID }
        func rows(_ group: ShiftTaskGroup) -> [ShiftTaskRow] {
            mine.filter { ShiftTaskGroup($0) == group }.map { ShiftTaskRow(task: $0, done: done[$0.key]) }
        }
        opening = opened ? rows(.opening) : []
        shift = rows(.shift)
        closing = rows(.closing)
    }

    var isEmpty: Bool { opening.isEmpty && shift.isEmpty && closing.isEmpty }

    var rows: [ShiftTaskRow] { opening + shift + closing }
    var doneCount: Int { rows.filter(\.isDone).count }

    /// "3 of 10 done".
    var progressLine: String { "\(doneCount) of \(rows.count) done" }
}
