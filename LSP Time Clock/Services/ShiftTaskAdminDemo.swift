#if DEBUG
import Foundation

// MARK: - Shift Tasks editor: DEBUG demo and stand-in
//
// `-shiftTasksAdminDemo <mode>` (read with
// `UserDefaults.standard.string(forKey: "shiftTasksAdminDemo")`) puts the
// Shift Tasks section on an in-memory stand-in for the server: no network,
// nothing saved anywhere. Modes: `basic`; `conflict` (the next save answers
// `changed`); `offline` (calls fail after the first load); `notready`
// (calls answer "not switched on yet"). Use it with `-seedDemoRoster
// -openAdminPIN`, and `-shiftTasksDemo` so the rest of the app is offline too.
//
// Every name, task and badge here is invented. Compiled out of Release builds.

enum ShiftTaskAdminDemo {
    static let defaultsKey = "shiftTasksAdminDemo"

    enum Mode: String, CaseIterable {
        case basic, conflict, offline, notready
    }

    static var mode: Mode? {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Mode.init(rawValue:))
    }

    static var isActive: Bool { mode != nil }

    /// An invented editor's badge, for "Demo: scan an editor's badge".
    static let editorTag = "0019990101"
    /// A second invented editor.
    static let secondEditorTag = "0019990102"
    /// An invented person who is not an editor, for "Demo: scan another badge".
    static let otherTag = "0019990199"

    static let editorName = "Paloma Reyes"
    static let secondEditorName = "Iris Montoya"

    /// Invented coordinators (the demo roster's names).
    static let coordinators = [
        ShiftCoordinator(id: "6c1d0000-0000-4000-8000-000000000001", name: "Bea Castellano"),
        ShiftCoordinator(id: "6c1d0000-0000-4000-8000-000000000002", name: "Carmen Ibarra"),
        ShiftCoordinator(id: "6c1d0000-0000-4000-8000-000000000003", name: "Frida Ortega"),
        ShiftCoordinator(id: "6c1d0000-0000-4000-8000-000000000004", name: "Hana Silva"),
    ]

    /// About twelve invented manual tasks in four parts.
    static let library = [
        ShiftLibraryGroup(groupID: "demo-open", title: "Opening the studio", part: "opening", tasks: [
            ShiftLibraryTask(id: "demo-open-1", text: "Unlock the front door and turn on the lights"),
            ShiftLibraryTask(id: "demo-open-2", text: "Start the check-in iPad and the speakers"),
            ShiftLibraryTask(id: "demo-open-3", text: "Fill the water station"),
        ], position: 0),
        ShiftLibraryGroup(groupID: "demo-desk", title: "Front desk", part: "shift", tasks: [
            ShiftLibraryTask(id: "demo-desk-1", text: "Greet members and check them in for each class"),
            ShiftLibraryTask(id: "demo-desk-2", text: "Answer messages in the front desk inbox"),
            ShiftLibraryTask(id: "demo-desk-3", text: "Restock towels in both studios"),
        ], position: 1),
        ShiftLibraryGroup(groupID: "demo-red", title: "Red room", part: "cleaning", tasks: [
            ShiftLibraryTask(id: "demo-red-1", text: "Wipe the mirror"),
            ShiftLibraryTask(id: "demo-red-2", text: "Wipe down mats and props"),
            ShiftLibraryTask(id: "demo-red-3", text: "Sweep the floor"),
        ], position: 2),
        ShiftLibraryGroup(groupID: "demo-close", title: "Closing the studio", part: "closing", tasks: [
            ShiftLibraryTask(id: "demo-close-1", text: "Run the laundry and fold the clean towels"),
            ShiftLibraryTask(id: "demo-close-2", text: "Count the till"),
            ShiftLibraryTask(id: "demo-close-3", text: "Turn off the speakers and lights, then lock the front door"),
        ], position: 3),
    ]

    /// The stand-in with the demo content for `mode`.
    @MainActor
    static func makeStandIn(mode: Mode, now: @escaping () -> Date = Date.init) -> ShiftTaskAdminStandIn {
        let standIn = ShiftTaskAdminStandIn(mode: mode, now: now)
        standIn.seedDemoContent()
        return standIn
    }
}

/// An in-memory server that follows the contract's rules closely enough to
/// click through every flow: validation, the day's order, skip, override,
/// the 300 cap, the stamp check (every change moves `updated_at`), the
/// badge check and the change log.
@MainActor
final class ShiftTaskAdminStandIn: ShiftTaskAdminBackend {
    let slug: String
    var mode: ShiftTaskAdminDemo.Mode
    var now: () -> Date

    private(set) var rows: [ShiftAssignment] = []
    var groups: [ShiftLibraryGroup] = ShiftTaskAdminDemo.library
    var coordinators: [ShiftCoordinator] = ShiftTaskAdminDemo.coordinators
    /// Badge tag to editor. A tag not here is not an editor's.
    var editors: [String: ShiftEditorIdentity] = [
        ShiftTaskAdminDemo.editorTag: ShiftEditorIdentity(id: "5e1d0000-0000-4000-8000-000000000001", name: ShiftTaskAdminDemo.editorName),
        ShiftTaskAdminDemo.secondEditorTag: ShiftEditorIdentity(id: "5e1d0000-0000-4000-8000-000000000002", name: ShiftTaskAdminDemo.secondEditorName),
    ]
    /// Date to assignment id to who ticked it.
    var done: [String: [String: ShiftDone]] = [:]
    private(set) var log: [ShiftHistoryEntry] = []

    // Knobs for the self-test.
    /// The next save or override answers `changed` (as if the portal had just edited the row).
    var answerChangedNext = false
    /// The write with this number (1 is the first) gets no answer: nothing is applied.
    var dropConnectionAtWrite: Int?
    /// Before the write with this number runs, the badge is taken off the editors list.
    var removeBadgeAtWrite: Int?
    /// Every call fails with no connection.
    var isOffline = false
    /// A short wait before the badge check and each write, so the demo
    /// shows "Checking badge" and "Saving as NAME". Zero for the self-test.
    var demoDelay: Duration = .zero

    private func pause() async {
        if demoDelay > .zero { try? await Task.sleep(for: demoDelay) }
    }

    /// Write calls that reached the stand-in, refused ones included.
    private(set) var writeCount = 0
    /// The badge each write call carried, in memory only.
    private(set) var writeBadges: [String] = []
    /// Every call, by RPC name, in order.
    private(set) var calls: [String] = []

    private var listedOnce = false
    private var clock: Int64
    private var nextHistoryID: Int64 = 1

    init(mode: ShiftTaskAdminDemo.Mode = .basic, slug: String = SupabaseConfig.studioOpsSlug, now: @escaping () -> Date = Date.init) {
        self.mode = mode
        self.slug = slug
        self.now = now
        self.clock = Int64((now().timeIntervalSince1970 - 86_400) * 1_000_000)
        answerChangedNext = mode == .conflict
    }

    var today: String { ShiftAdmin.today(now: now()) }
    var index: ShiftLibraryIndex { ShiftLibraryIndex(groups) }

    // MARK: Reads

    func list(from: String, to: String) async throws -> ShiftAssignList {
        try gate(ShiftAdminRPC.list)
        guard let first = ShiftAdmin.cleanDate(from), let last = ShiftAdmin.cleanDate(to), first <= last else {
            throw ShiftAdminError.refused(.badRange, latest: nil)
        }
        var dates: [String] = []
        var date = first
        while date <= last {
            dates.append(date)
            guard dates.count <= 62 else { throw ShiftAdminError.refused(.badRange, latest: nil) }
            date = ShiftAdmin.addDays(date, 1)
        }
        var days: [String: [ShiftDayItem]] = [:]
        for date in dates {
            days[date] = ShiftAdmin.resolve(rows, library: index, date: date).map { item in
                var item = item
                item.done = done[date]?[item.key]
                return item
            }
        }
        listedOnce = true
        return ShiftAssignList(today: today, assignments: rows, days: days, coordinators: coordinators)
    }

    func library() async throws -> [ShiftLibraryGroup] {
        try gate(ShiftAdminRPC.library)
        return groups
    }

    func history(limit: Int, before: Int64?) async throws -> [ShiftHistoryEntry] {
        try gate(ShiftAdminRPC.history)
        let newest = log.reversed().filter { before == nil || $0.id < before! }
        return Array(newest.prefix(max(1, min(200, limit))))
    }

    func checkEditor(badge: String) async throws -> ShiftEditorIdentity {
        await pause()
        let tag = badge.trimmed
        guard !tag.isEmpty else { throw ShiftAdminError.missingBadge }
        try gate(ShiftAdminRPC.editorCheck)
        guard let editor = editors[tag] else { throw ShiftAdminError.refused(.notEditor, latest: nil) }
        return editor
    }

    // MARK: Writes

    @discardableResult
    func save(_ assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? {
        await pause()
        let editor = try beginWrite(ShiftAdminRPC.save, badge: badge)
        var row = try clean(assignment, forOverride: false)
        if let id = assignment["id"]?.stringValue?.lowercased() {
            guard let i = rows.firstIndex(where: { $0.id == id }) else { throw ShiftAdminError.refused(.notFound, latest: nil) }
            try checkStamp(assignment, index: i)
            let before = rows[i]
            row.id = id
            row.createdAt = before.createdAt
            stamp(&row, by: editor)
            rows[i] = row
            if before.skipDates != row.skipDates && sameExceptSkips(before, row) {
                record(row.skipDates.count > before.skipDates.count ? "skipped" : "unskipped", row, by: editor,
                       dates: Array(Set(row.skipDates).symmetricDifference(before.skipDates)).sorted())
            } else {
                record("changed", row, by: editor)
            }
        } else {
            guard rows.count < ShiftAdmin.rowLimit else { throw ShiftAdminError.refused(.tooMany, latest: nil) }
            row.id = UUID().uuidString.lowercased()
            row.createdAt = nextStamp()
            stamp(&row, by: editor)
            rows.append(row)
            record("added", row, by: editor)
        }
        return row
    }

    func delete(id: String, badge: String) async throws {
        await pause()
        let editor = try beginWrite(ShiftAdminRPC.delete, badge: badge)
        guard let i = rows.firstIndex(where: { $0.id == id.lowercased() }) else { return }
        let row = rows.remove(at: i)
        record("removed", row, by: editor)
    }

    @discardableResult
    func skip(id: String, date: String, skip: Bool, badge: String) async throws -> ShiftAssignment? {
        await pause()
        let editor = try beginWrite(ShiftAdminRPC.skip, badge: badge)
        guard let i = rows.firstIndex(where: { $0.id == id.lowercased() }) else { throw ShiftAdminError.refused(.notFound, latest: nil) }
        guard rows[i].isRepeating, let date = ShiftAdmin.cleanDate(date) else { throw ShiftAdminError.refused(.badAssignment, latest: nil) }
        var set = Set(rows[i].skipDates)
        let changed = skip ? set.insert(date).inserted : set.remove(date) != nil
        rows[i].skipDates = Array(set.sorted().suffix(60))
        stamp(&rows[i], by: editor)
        if changed { record(skip ? "skipped" : "unskipped", rows[i], by: editor, dates: [date]) }
        return rows[i]
    }

    @discardableResult
    func override(id: String, date: String, assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? {
        await pause()
        let editor = try beginWrite(ShiftAdminRPC.override, badge: badge)
        guard let i = rows.firstIndex(where: { $0.id == id.lowercased() }) else { throw ShiftAdminError.refused(.notFound, latest: nil) }
        guard rows[i].isRepeating, let date = ShiftAdmin.cleanDate(date), ShiftAdmin.appliesOn(rows[i], date) else {
            throw ShiftAdminError.refused(.badAssignment, latest: nil)
        }
        try checkStamp(assignment, index: i)
        var once = try clean(assignment, forOverride: true)
        guard rows.count < ShiftAdmin.rowLimit else { throw ShiftAdminError.refused(.tooMany, latest: nil) }
        once.repeats = .once
        once.onDate = date
        once.id = UUID().uuidString.lowercased()
        once.createdAt = nextStamp()
        stamp(&once, by: editor)
        rows[i].skipDates = Array(Set(rows[i].skipDates + [date]).sorted().suffix(60))
        stamp(&rows[i], by: editor)
        rows.append(once)
        record("added", once, by: editor)
        record("skipped", rows[i], by: editor, dates: [date])
        return once
    }

    /// As if the admin portal had changed a row: a new note and a new stamp.
    func portalEdit(_ id: String, note: String) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].note = note
        rows[i].updatedAt = nextStamp()
        rows[i].updatedByName = "An admin"
        record("changed", rows[i], by: nil, via: "web", byName: "chair@example.com")
    }

    // MARK: The server's rules

    private func gate(_ function: String) throws {
        calls.append(function)
        if mode == .notready { throw ShiftAdminError.notSwitchedOn }
        if isOffline || (mode == .offline && listedOnce) { throw ShiftAdminError.noConnection }
    }

    /// Order: an empty badge never goes out; then no connection; then the
    /// badge (`not-editor`); then the call's own rules.
    private func beginWrite(_ function: String, badge: String) throws -> ShiftEditorIdentity {
        let tag = badge.trimmed
        guard !tag.isEmpty else { throw ShiftAdminError.missingBadge }
        try gate(function)
        writeCount += 1
        writeBadges.append(tag)
        if removeBadgeAtWrite == writeCount { editors[tag] = nil }
        if dropConnectionAtWrite == writeCount { throw ShiftAdminError.cannotTellIfSaved }
        guard let editor = editors[tag] else { throw ShiftAdminError.refused(.notEditor, latest: nil) }
        return editor
    }

    private func checkStamp(_ payload: [String: ShiftJSON], index i: Int) throws {
        if answerChangedNext {
            answerChangedNext = false
            // As if the portal had just changed the row.
            rows[i].note = "Changed in the admin portal"
            rows[i].updatedAt = nextStamp()
            rows[i].updatedByName = "An admin"
            throw ShiftAdminError.refused(.changed, latest: rows[i])
        }
        guard let sent = payload["if_updated_at"], !sent.isNull else { return }
        guard let stamp = sent.stringValue, SupabaseDate.parse(stamp) != nil else {
            throw ShiftAdminError.refused(.badAssignment, latest: nil)
        }
        if stamp != rows[i].updatedAt { throw ShiftAdminError.refused(.changed, latest: rows[i]) }
    }

    private static let readOnlyKeys: Set<String> = ["slug", "created_at", "updated_at", "updated_by", "updated_by_name", "employee_name"]

    /// The row a payload describes, or the reason it is refused.
    private func clean(_ p: [String: ShiftJSON], forOverride: Bool) throws -> ShiftAssignment {
        let bad = ShiftAdminError.refused(.badAssignment, latest: nil)
        for key in p.keys where !ShiftAssignmentDraft.saveKeys.contains(key) && !Self.readOnlyKeys.contains(key) {
            throw bad
        }
        if let stamp = p["if_updated_at"], !stamp.isNull, stamp.stringValue.flatMap(SupabaseDate.parse) == nil { throw bad }
        let taskID = p["task_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let text = p["text"]?.stringValue?.trimmed
        guard (taskID != nil) != (text.map { !$0.isEmpty } ?? false) else { throw bad }
        if let text, taskID == nil, ShiftAdmin.charLength(text) > ShiftAdmin.textLimit { throw bad }
        var row = ShiftAssignment(id: "", taskID: taskID, text: taskID == nil ? text : nil)
        switch p["shift"] ?? .null {
        case .null: row.shift = nil
        case .string(let value) where value == "opening" || value == "closing": row.shift = value
        default: throw bad
        }
        switch p["at_time"] ?? .null {
        case .null: row.atTime = nil
        case .string(let value):
            guard let time = ShiftAdminDecode.clock(value) else { throw bad }
            row.atTime = time
        default: throw bad
        }
        switch p["note"] ?? .null {
        case .null: row.note = nil
        case .string(let value):
            guard ShiftAdmin.charLength(value.trimmed) <= ShiftAdmin.noteLimit else { throw bad }
            row.note = value.trimmed.isEmpty ? nil : value.trimmed
        default: throw bad
        }
        switch p["employee_id"] ?? .null {
        case .null: row.employeeID = nil
        case .string(let value):
            guard UUID(uuidString: value) != nil else { throw bad }
            row.employeeID = value.lowercased()
        default: throw bad
        }
        if !forOverride {
            guard let repeats = p["repeat"]?.stringValue.flatMap(ShiftRepeat.init(rawValue:)) else { throw bad }
            row.repeats = repeats
            switch repeats {
            case .once:
                guard let day = ShiftAdmin.cleanDate(p["on_date"]?.stringValue) else { throw bad }
                row.onDate = day
            case .weekly, .daily:
                if repeats == .weekly {
                    guard case .array(let values) = p["weekdays"] ?? .null, !values.isEmpty else { throw bad }
                    var days: [Int] = []
                    for value in values {
                        guard case .int(let day) = value, (1...7).contains(day) else { throw bad }
                        days.append(day)
                    }
                    row.weekdays = Array(Set(days)).sorted()
                }
                row.startsOn = try optionalDate(p["starts_on"])
                row.endsOn = try optionalDate(p["ends_on"])
                if let starts = row.startsOn, let ends = row.endsOn, ends < starts { throw bad }
                if case .array(let values) = p["skip_dates"] ?? .null {
                    let dates = try values.map { value -> String in
                        guard let day = ShiftAdmin.cleanDate(value.stringValue) else { throw bad }
                        return day
                    }
                    row.skipDates = Array(Array(Set(dates)).sorted().suffix(60))
                }
            }
        }
        if let taskID {
            guard let task = index[taskID] else { throw ShiftAdminError.refused(.badTask, latest: nil) }
            if ShiftAdmin.fixedWhen(task.part) != nil { row.shift = nil }
        }
        if let person = row.employeeID {
            let known = coordinators.contains { $0.id == person } || rows.contains { $0.employeeID == person }
            guard known else { throw ShiftAdminError.refused(.badEmployee, latest: nil) }
            row.employeeName = coordinators.first { $0.id == person }?.name
                ?? rows.first { $0.employeeID == person }?.employeeName
        }
        return row
    }

    private func optionalDate(_ value: ShiftJSON?) throws -> String? {
        guard let value, !value.isNull else { return nil }
        guard let day = ShiftAdmin.cleanDate(value.stringValue) else { throw ShiftAdminError.refused(.badAssignment, latest: nil) }
        return day
    }

    private func sameExceptSkips(_ a: ShiftAssignment, _ b: ShiftAssignment) -> Bool {
        var a = a, b = b
        a.skipDates = []; b.skipDates = []
        a.updatedAt = nil; b.updatedAt = nil
        a.updatedByName = nil; b.updatedByName = nil
        return a == b
    }

    /// Every change moves `updated_at` forward by 2 ms.
    private func nextStamp() -> String {
        clock = max(clock + 2_000, Int64(now().timeIntervalSince1970 * 1_000_000))
        let date = Date(timeIntervalSince1970: TimeInterval(clock / 1_000_000))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%06lld+00:00",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0, clock % 1_000_000)
    }

    private func stamp(_ row: inout ShiftAssignment, by editor: ShiftEditorIdentity?) {
        row.updatedAt = nextStamp()
        row.updatedByName = editor?.name
    }

    private func record(_ action: String, _ row: ShiftAssignment, by editor: ShiftEditorIdentity?,
                        via: String = "kiosk", byName: String? = nil, dates: [String] = []) {
        log.append(ShiftHistoryEntry(
            id: nextHistoryID, at: SupabaseDate.string(from: now()), by: byName ?? editor?.name,
            via: editor == nil && byName == nil ? "system" : via, action: action,
            title: ShiftAdmin.title(of: row, library: index), dates: dates
        ))
        nextHistoryID += 1
    }

    // MARK: Demo content

    /// About nine invented assignments: one-day, daily and weekly; one
    /// with a time, one with a note, one for a demo coordinator, one
    /// closing, one skipped today, one whose manual task is gone, three
    /// already done today by invented short names.
    func seedDemoContent() {
        let today = self.today
        let at = { (minutesAgo: Double) -> String in
            let now = self.now()
            let start = ShiftTasks.chicagoCalendar.startOfDay(for: now)
            return SupabaseDate.string(from: min(now, max(start.addingTimeInterval(60), now.addingTimeInterval(-minutesAgo * 60))))
        }
        func add(_ row: ShiftAssignment) -> ShiftAssignment {
            var row = row
            row.id = UUID().uuidString.lowercased()
            row.createdAt = nextStamp()
            row.updatedAt = nextStamp()
            row.updatedByName = ShiftTaskAdminDemo.editorName
            rows.append(row)
            return row
        }
        let frida = ShiftTaskAdminDemo.coordinators[2]
        let water = add(ShiftAssignment(id: "", text: "Refill the water station", onDate: today, atTime: "14:30"))
        let unlock = add(ShiftAssignment(id: "", taskID: "demo-open-1", repeats: .daily))
        _ = add(ShiftAssignment(id: "", taskID: "demo-desk-2", repeats: .weekly, weekdays: [1, 5], note: "Use the blue cloths"))
        _ = add(ShiftAssignment(id: "", text: "Check the lost and found box", repeats: .daily,
                                employeeID: frida.id, employeeName: frida.name))
        _ = add(ShiftAssignment(id: "", taskID: "demo-close-2", onDate: today))
        _ = add(ShiftAssignment(id: "", taskID: "demo-red-1", repeats: .daily, skipDates: [today]))
        _ = add(ShiftAssignment(id: "", taskID: "demo-gone", repeats: .weekly, weekdays: [2, 4]))
        let mats = add(ShiftAssignment(id: "", taskID: "demo-red-2", onDate: today))
        _ = add(ShiftAssignment(id: "", text: "Water the plants by the window", repeats: .daily,
                                startsOn: ShiftAdmin.addDays(today, 1), endsOn: ShiftAdmin.addDays(today, 14)))
        done[today] = [
            unlock.id: ShiftDone(name: "Ana R.", at: at(190)),
            water.id: ShiftDone(name: "Bea C.", at: at(40)),
            mats.id: ShiftDone(name: "Luz M.", at: at(75)),
        ]
        let editor = editors[ShiftTaskAdminDemo.editorTag]
        record("added", water, by: editor)
        record("changed", unlock, by: nil, via: "web", byName: "chair@example.com")
        record("skipped", rows[5], by: editors[ShiftTaskAdminDemo.secondEditorTag], dates: [today])
    }
}

extension ShiftTaskAdminModel {
    /// DEBUG demo only: "Demo: scan an editor's badge".
    func demoScanEditorBadge() async {
        guard isDemo else { return }
        await badgeScanned(ShiftTaskAdminDemo.editorTag)
    }

    /// DEBUG demo only: "Demo: scan another badge" (not an editor's).
    func demoScanOtherBadge() async {
        guard isDemo else { return }
        await badgeScanned(ShiftTaskAdminDemo.otherTag)
    }
}
#endif
