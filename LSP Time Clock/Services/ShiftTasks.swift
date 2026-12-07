import Foundation
import SwiftData

// MARK: - Cached plan
//
// Today's assigned tasks for coordinators, from `studio_ops_kiosk_plan`
// (see the website repo's `src/lib/opsManual/README.md`, "Time Clock link").
// The kiosk only ever reads the plan: it is cached whole so the clock-out
// card still works when the studio Wi-Fi is down, and it is only trusted on
// the Chicago day the server stamped it with.

/// One item of the resolved assigned list.
nonisolated struct ShiftTask: Codable, Equatable, Sendable, Identifiable {
    /// The assignment id; what the sign-off sends back in `p_done`.
    var key: String
    var text: String
    var note: String?
    /// "HH:MM" (24-hour) or nil.
    var time: String?
    /// "opening", "closing", or nil for every shift.
    var when: String?
    /// The manual part ("opening", "shift", "cleaning", …) or "assigned".
    var part: String?
    var groupTitle: String?
    /// Set when the task is for one coordinator only; nil is for anyone.
    var employeeID: UUID? = nil

    var id: String { key }
}

/// Someone already did this task today (any run of the studio).
nonisolated struct ShiftTaskDone: Codable, Equatable, Sendable {
    var key: String
    /// Short name, "Ana R.".
    var name: String?
    var at: Date?
}

/// A run already linked to a punch (for example a phone checklist).
nonisolated struct ShiftTaskRun: Codable, Equatable, Sendable {
    var punchID: UUID
    var parts: [String]
    var ticked: [String]
    var submittedAt: Date?
    /// The same keys as `ticked`, with the time each was ticked.
    var ticks: [String: Date] = [:]
    /// The keys the iPad ticked; only these can be taken back from here.
    var kioskTicked: [String] = []

    enum CodingKeys: String, CodingKey {
        case punchID, parts, ticked, submittedAt, ticks, kioskTicked
    }
}

extension ShiftTaskRun {
    /// Written by hand so a plan cached before `ticks` / `kioskTicked`
    /// existed still loads (both read as empty).
    nonisolated init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        punchID = try c.decode(UUID.self, forKey: .punchID)
        parts = try c.decode([String].self, forKey: .parts)
        ticked = try c.decode([String].self, forKey: .ticked)
        submittedAt = try c.decodeIfPresent(Date.self, forKey: .submittedAt)
        ticks = try c.decodeIfPresent([String: Date].self, forKey: .ticks) ?? [:]
        kioskTicked = try c.decodeIfPresent([String].self, forKey: .kioskTicked) ?? []
    }
}

nonisolated struct ShiftPlan: Codable, Equatable, Sendable {
    /// The server's Chicago date, "YYYY-MM-DD".
    var today: String
    var assigned: [ShiftTask]
    var day: [ShiftTaskDone]
    var runs: [ShiftTaskRun]
    var fetchedAt: Date

    func run(for punchID: UUID) -> ShiftTaskRun? {
        runs.first { $0.punchID == punchID }
    }
}

/// What one local sign-off row (a mid-shift draft or a final sign-off)
/// says is done, for overlaying onto the cached plan.
nonisolated struct ShiftLocalTicks: Equatable, Sendable {
    var punchID: UUID
    /// Short name, "Ana R.".
    var name: String?
    var keys: [String]
    /// Tick time per key; a key without one uses `savedAt`.
    var times: [String: Date]
    var savedAt: Date
    /// Ticks this iPad is taking back (a draft's pending `p_undone`).
    var undone: [String] = []
}

/// Ticked keys and their tick times, as one sign-off row carries them, and
/// the iPad's own earlier ticks being taken back. `keys` and `undone` never
/// share a key.
nonisolated struct ShiftTicks: Equatable, Sendable {
    var keys: [String]
    var times: [String: Date]
    var undone: [String] = []
}

/// A mid-shift save the server accepted: the run as stored after it.
nonisolated struct ShiftTickResult: Equatable, Sendable {
    var runID: UUID?
    var submitted: Bool
    var ticks: [String: Date]
    var kioskTicked: [String]
}

// MARK: - Pure rules

/// The rules behind the clock-out card, kept free of SwiftUI and SwiftData so
/// the self-test can check them directly.
nonisolated enum ShiftTasks {

    /// Longest skip note the server keeps.
    static let noteLimit = 1_500

    static let chicago = TimeZone(identifier: "America/Chicago") ?? .current

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = chicago
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static var chicagoCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = chicago
        return calendar
    }

    /// "YYYY-MM-DD" of `date` in the studio's time zone.
    static func chicagoDay(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    /// A cached plan is only good for the day it was made.
    static func isUsable(_ plan: ShiftPlan?, now: Date = Date()) -> Bool {
        guard let plan else { return false }
        return plan.today == chicagoDay(now)
    }

    /// `when` null applies to every run; opening and closing only to a run
    /// that opened or is closing. A task for one coordinator applies only to
    /// that employee's punch.
    static func applicable(_ tasks: [ShiftTask], opened: Bool, closing: Bool, employeeID: UUID? = nil) -> [ShiftTask] {
        tasks.filter { task in
            if let only = task.employeeID, only != employeeID { return false }
            return switch task.when ?? "" {
            case "opening": opened
            case "closing": closing
            default: true
            }
        }
    }

    /// Clock-out: a plan is for one Chicago day, so it only applies to a
    /// punch that began on that day. A coordinator who clocked in yesterday
    /// and clocks out after midnight gets no card and no sign-off.
    static func planMatchesPunch(_ plan: ShiftPlan, clockIn: Date) -> Bool {
        chicagoDay(clockIn) == plan.today
    }

    /// Clock-out: does any shift choice (opening, mid-day, closing) leave
    /// this employee at least one task? The card shows when it does, so a
    /// default of mid-day never hides opening or closing tasks.
    static func hasTasksForAnyPart(_ plan: ShiftPlan, employeeID: UUID?) -> Bool {
        ShiftPart.allCases.contains { part in
            !applicable(plan.assigned, opened: part.opened, closing: part.closing, employeeID: employeeID).isEmpty
        }
    }

    /// A plan older than this says when it was fetched.
    static let staleAfter: TimeInterval = 15 * 60

    /// `line`, with " · as of 9:41 AM" appended when the plan was fetched
    /// more than `staleAfter` ago. `formatTime` is the screen's time
    /// formatter, passed in so this stays free of UI state.
    static func withFreshness(_ line: String, fetchedAt: Date, now: Date, formatTime: (Date) -> String) -> String {
        guard now.timeIntervalSince(fetchedAt) > staleAfter else { return line }
        return "\(line) · as of \(formatTime(fetchedAt))"
    }

    /// Tick times to send with a sign-off: only for keys in `done`, the
    /// keys actually sent, so a box ticked under another shift choice (or
    /// already done elsewhere) never carries a time.
    static func doneTimes(_ tickedAt: [String: Date], done: [String]) -> [String: Date] {
        let sent = Set(done)
        return tickedAt.filter { sent.contains($0.key) }
    }

    // MARK: Mid-shift saves

    /// `base` plus `added`: keys are the union (base order, then new keys
    /// in their order); a key keeps the first time recorded for it; only
    /// keys in the union carry a time.
    static func mergeTicks(_ base: ShiftTicks, adding added: ShiftTicks) -> ShiftTicks {
        var keys = base.keys
        var seen = Set(keys)
        for key in added.keys where !seen.contains(key) {
            keys.append(key)
            seen.insert(key)
        }
        var times: [String: Date] = [:]
        for key in keys {
            if let first = base.times[key] ?? added.times[key] { times[key] = first }
        }
        return ShiftTicks(keys: keys, times: times)
    }

    /// Another "Save and keep working" on the same punch. `now.keys` are
    /// the boxes ticked on this visit, `now.undone` the iPad's own earlier
    /// ticks taken back on it. Keys: (draft keys plus ticked now) minus
    /// unticked now; a key keeps its first time, an unticked one loses
    /// it. Pending undone: (draft undone minus ticked now) plus unticked
    /// now. Ticking a key again clears its pending undo.
    static func updatedDraft(_ draft: ShiftTicks?, saving now: ShiftTicks) -> ShiftTicks {
        let base = draft ?? ShiftTicks(keys: [], times: [:])
        let untickedNow = Set(now.undone)
        let merged = mergeTicks(base, adding: now)
        let keys = merged.keys.filter { !untickedNow.contains($0) }
        let keySet = Set(keys)
        let tickedNow = Set(now.keys)
        var undone = base.undone.filter { !tickedNow.contains($0) }
        for key in now.undone where !undone.contains(key) { undone.append(key) }
        return ShiftTicks(
            keys: keys,
            times: merged.times.filter { keySet.contains($0.key) },
            undone: undone.filter { !keySet.contains($0) }
        )
    }

    /// Clock-out: the final sign-off carries what was ticked now plus the
    /// draft's keys, each with the earliest time recorded for it, minus
    /// every key being taken back (the draft's pending ones and the ones
    /// unticked now). `undone` of the result is what still has to reach
    /// the server before the sign-off (an undo-only row). The same rule as
    /// `updatedDraft`, so a key taken back earlier and ticked again now is
    /// sent as done.
    static func foldDraft(_ draft: ShiftTicks?, intoFinal final: ShiftTicks) -> ShiftTicks {
        updatedDraft(draft, saving: final)
    }

    /// A `day` entry that is this run's own tick of `key`: its time matches
    /// the run's time for the key (within a second), or, when the run has
    /// no time for it, its name is `name`. Someone else's entry never is.
    static func isOwnDayEntry(_ entry: ShiftTaskDone, runTicks: [String: Date], name: String?) -> Bool {
        if let runAt = runTicks[entry.key] {
            guard let at = entry.at else { return false }
            return abs(at.timeIntervalSince(runAt)) <= 1
        }
        guard let name, let entryName = entry.name else { return false }
        return entryName == name
    }

    /// Takes `keys` back from `punchID`'s run (ticked, ticks, kiosk_ticked)
    /// and drops their `day` entries when they are that run's own ticks.
    static func removingTicks(_ keys: Set<String>, punchID: UUID, name: String?, from plan: ShiftPlan) -> ShiftPlan {
        guard !keys.isEmpty else { return plan }
        var plan = plan
        let index = plan.runs.firstIndex { $0.punchID == punchID }
        let runTicks = index.map { plan.runs[$0].ticks } ?? [:]
        plan.day.removeAll { keys.contains($0.key) && isOwnDayEntry($0, runTicks: runTicks, name: name) }
        if let index {
            plan.runs[index].ticked.removeAll { keys.contains($0) }
            plan.runs[index].kioskTicked.removeAll { keys.contains($0) }
            for key in keys { plan.runs[index].ticks[key] = nil }
        }
        return plan
    }

    /// The cached plan after an accepted mid-shift save, until the next
    /// pull: the punch's run becomes the run in the answer (a run with no
    /// parts is added when the plan has none), and `day` entries of keys
    /// taken back that were the run's own ticks go. A null `run_id` (nothing
    /// was ticked and there is no run) leaves the plan alone.
    static func applyTick(_ plan: ShiftPlan, punchID: UUID, answer: ShiftTickResult, undone: [String],
                          name: String?, savedAt: Date) -> ShiftPlan {
        guard answer.runID != nil else { return plan }
        let gone = Set(undone).subtracting(answer.ticks.keys)
        var plan = removingTicks(gone, punchID: punchID, name: name, from: plan)
        let index: Int
        if let found = plan.runs.firstIndex(where: { $0.punchID == punchID }) {
            index = found
        } else {
            plan.runs.append(ShiftTaskRun(punchID: punchID, parts: [], ticked: [], submittedAt: nil))
            index = plan.runs.count - 1
        }
        plan.runs[index].ticks = answer.ticks
        plan.runs[index].ticked = answer.ticks.keys.sorted()
        plan.runs[index].kioskTicked = answer.kioskTicked
        if answer.submitted, plan.runs[index].submittedAt == nil {
            plan.runs[index].submittedAt = savedAt
        }
        return plan
    }

    /// "Ana R.": first name and last initial, never a full last name. Nil
    /// when there is no first name.
    static func shortName(first: String, last: String) -> String? {
        let first = first.trimmingCharacters(in: .whitespaces)
        guard !first.isEmpty else { return nil }
        guard let initial = last.trimmingCharacters(in: .whitespaces).first else { return first }
        return "\(first) \(String(initial).uppercased())."
    }

    /// The cached plan with ticks saved on this iPad laid over it, so they
    /// show as done straight away, offline included. Only rows saved on
    /// the plan's day count. A key the server's day list already has keeps
    /// the server's entry; otherwise the earliest local tick wins. Never
    /// adds a task, so counts can't exceed the total.
    ///
    /// A row's pending undone keys come off first: out of its punch's run
    /// and, when they were that run's own ticks, out of `day`
    /// (`removingTicks`). A key that punch is taking back is never laid on
    /// again.
    static func overlay(_ plan: ShiftPlan, local: [ShiftLocalTicks]) -> ShiftPlan {
        let today = local.filter { chicagoDay($0.savedAt) == plan.today }
        var plan = plan
        var undoneByPunch: [UUID: Set<String>] = [:]
        for ticks in today where !ticks.undone.isEmpty {
            plan = removingTicks(Set(ticks.undone), punchID: ticks.punchID, name: ticks.name, from: plan)
            undoneByPunch[ticks.punchID, default: []].formUnion(ticks.undone)
        }
        let serverDone = Set(plan.day.map(\.key))
        var added: [String: ShiftTaskDone] = [:]
        for ticks in today {
            let undone = undoneByPunch[ticks.punchID] ?? []
            for key in ticks.keys where !serverDone.contains(key) && !undone.contains(key) {
                let at = ticks.times[key] ?? ticks.savedAt
                if let existing = added[key], (existing.at ?? .distantFuture) <= at { continue }
                added[key] = ShiftTaskDone(key: key, name: ticks.name, at: at)
            }
        }
        guard !added.isEmpty else { return plan }
        var overlaid = plan
        overlaid.day += added.keys.sorted().compactMap { added[$0] }
        return overlaid
    }

    /// Clock-out card defaults, never both. A run already linked to the
    /// punch knows its parts (one holding both reads as closing); otherwise
    /// the earliest coordinator punch of the day opened, and the last
    /// coordinator still on the clock is closing. When the local rule says
    /// both, closing wins: this serves the clock-out card.
    static func defaultParts(
        run: ShiftTaskRun?,
        isEarliestCoordinatorToday: Bool,
        otherCoordinatorsOnClock: Int
    ) -> (opened: Bool, closing: Bool) {
        let part: ShiftPart = if let run {
            ShiftPart(opened: run.parts.contains("opening"), closing: run.parts.contains("closing"))
        } else {
            ShiftPart(opened: isEarliestCoordinatorToday, closing: otherCoordinatorsOnClock == 0)
        }
        return (part.opened, part.closing)
    }

    /// Clock-in: do this punch's opening tasks apply? A run linked to the
    /// punch decides when there is one (opening and not closing);
    /// otherwise the earliest coordinator punch today opens.
    static func opensAtClockIn(run: ShiftTaskRun?, isEarliestCoordinatorToday: Bool) -> Bool {
        if let run {
            return run.parts.contains("opening") && !run.parts.contains("closing")
        }
        return isEarliestCoordinatorToday
    }

    /// The latest `day` entry per key.
    private static func latestDay(_ plan: ShiftPlan) -> [String: ShiftTaskDone] {
        var done: [String: ShiftTaskDone] = [:]
        for entry in plan.day {
            if let existing = done[entry.key],
               (existing.at ?? .distantPast) >= (entry.at ?? .distantPast) {
                continue
            }
            done[entry.key] = entry
        }
        return done
    }

    /// Who already did what. A tick by any run today wins (it has a name and
    /// a time); a tick only this punch's own run knows about still counts.
    static func doneBy(plan: ShiftPlan, punchID: UUID) -> [String: ShiftTaskDone] {
        var done = latestDay(plan)
        for key in plan.run(for: punchID)?.ticked ?? [] where done[key] == nil {
            done[key] = ShiftTaskDone(key: key, name: nil, at: nil)
        }
        return done
    }

    /// Everything done today by anyone: the latest `day` entry per key,
    /// plus keys ticked by any run that `day` does not know yet (no name,
    /// no time).
    static func doneToday(plan: ShiftPlan) -> [String: ShiftTaskDone] {
        var done = latestDay(plan)
        for run in plan.runs {
            for key in run.ticked where done[key] == nil {
                done[key] = ShiftTaskDone(key: key, name: nil, at: nil)
            }
        }
        return done
    }

    /// The phone checklist: the base page, or one coordinator's own
    /// checklist when `punchID` is given (`?punch=<uuid, lowercased>`).
    static func checklistURL(punchID: UUID? = nil) -> URL {
        let base = SupabaseConfig.checklistURL
        guard let punchID,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        components.queryItems = [URLQueryItem(name: "punch", value: punchID.uuidString.lowercased())]
        return components.url ?? base
    }

    /// "08:00" → "8:00 AM". Nil for anything that isn't a clock time.
    static func displayTime(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let parts = raw.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        return "\(twelve):\(minute < 10 ? "0" : "")\(minute) \(hour < 12 ? "AM" : "PM")"
    }

    /// The quiet second line: time, room (cleaning tasks), note.
    static func detailLine(_ task: ShiftTask) -> String? {
        var pieces: [String] = []
        if let time = displayTime(task.time) { pieces.append(time) }
        if task.part == "cleaning", let room = task.groupTitle, !room.isEmpty { pieces.append(room) }
        if let note = task.note, !note.isEmpty { pieces.append(note) }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }

    /// Trimmed, capped note; nil when empty.
    static func cleanNote(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(noteLimit))
    }

    // MARK: Decoding

    /// Today's plan from a raw RPC answer, or nil for anything that is not a
    /// well-formed `{ ok: true, … }` (a refusal, a 404 page, junk).
    static func decodePlan(_ data: Data, fetchedAt: Date = Date()) -> ShiftPlan? {
        guard let wire = try? JSONDecoder().decode(ShiftPlanWire.self, from: data),
              wire.ok == true,
              let today = wire.today, isDayString(today) else { return nil }

        var seen: Set<String> = []
        var assigned: [ShiftTask] = []
        for item in wire.assigned?.compactMap(\.value) ?? [] {
            guard let key = item.key.map({ $0.lowercased() }), !key.isEmpty, !seen.contains(key),
                  let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
            else { continue }
            // A person's task whose id can't be read is left out, never shown
            // to everyone.
            var employeeID: UUID?
            if let raw = item.employeeID, !raw.isEmpty {
                guard let parsed = UUID(uuidString: raw) else { continue }
                employeeID = parsed
            }
            seen.insert(key)
            // An older answer has no `when`: it falls back to the part.
            let when: String? = item.hasWhen
                ? item.when
                : (item.part == "opening" || item.part == "closing" ? item.part : nil)
            assigned.append(ShiftTask(
                key: key,
                text: text,
                note: item.note.flatMap { $0.isEmpty ? nil : $0 },
                time: item.time,
                when: when == "opening" || when == "closing" ? when : nil,
                part: item.part,
                groupTitle: item.groupTitle,
                employeeID: employeeID
            ))
        }

        let day = (wire.day?.compactMap(\.value) ?? []).compactMap { entry -> ShiftTaskDone? in
            guard let key = entry.key?.lowercased(), !key.isEmpty else { return nil }
            return ShiftTaskDone(key: key, name: entry.name, at: entry.at.flatMap(SupabaseDate.parse))
        }

        let runs = (wire.runs?.compactMap(\.value) ?? []).compactMap { run -> ShiftTaskRun? in
            guard let raw = run.punchID, let punchID = UUID(uuidString: raw) else { return nil }
            var ticks: [String: Date] = [:]
            for (key, raw) in run.ticks ?? [:] {
                guard let raw = raw.value, let at = SupabaseDate.parse(raw) else { continue }
                ticks[key.lowercased()] = at
            }
            return ShiftTaskRun(
                punchID: punchID,
                parts: run.parts?.compactMap(\.value) ?? [],
                ticked: (run.ticked?.compactMap(\.value) ?? []).map { $0.lowercased() },
                submittedAt: run.submittedAt.flatMap(SupabaseDate.parse),
                ticks: ticks,
                kioskTicked: (run.kioskTicked?.compactMap(\.value) ?? []).map { $0.lowercased() }
            )
        }

        return ShiftPlan(today: today, assigned: assigned, day: day, runs: runs, fetchedAt: fetchedAt)
    }

    private static func isDayString(_ raw: String) -> Bool {
        raw.count == 10 && raw.enumerated().allSatisfy { index, c in
            index == 4 || index == 7 ? c == "-" : c.isASCII && c.isNumber
        }
    }

    /// What to do with a mid-shift save after the server answered it.
    enum TickOutcome: Equatable {
        case accepted(ShiftTickResult)
        /// `bad-punch` / `bad-done`: will never get better.
        case rejected(String)
        /// `forbidden`, `no-manual`, or an answer we can't read.
        case retryLater
    }

    static func tickOutcome(_ data: Data) -> TickOutcome {
        guard let answer = try? JSONDecoder().decode(ShiftTickAnswer.self, from: data) else { return .retryLater }
        if answer.ok == true {
            var ticks: [String: Date] = [:]
            for (key, raw) in answer.ticks ?? [:] {
                guard let raw = raw.value, let at = SupabaseDate.parse(raw) else { continue }
                ticks[key.lowercased()] = at
            }
            return .accepted(ShiftTickResult(
                runID: answer.runID.flatMap(UUID.init(uuidString:)),
                submitted: answer.submitted ?? false,
                ticks: ticks,
                kioskTicked: (answer.kioskTicked?.compactMap(\.value) ?? []).map { $0.lowercased() }
            ))
        }
        switch answer.reason {
        case "bad-punch", "bad-done": return .rejected(answer.reason ?? "")
        default: return .retryLater
        }
    }

    /// What to do with a sign-off after the server answered it.
    enum SignoffOutcome: Equatable {
        /// Filed (or already filed). Done.
        case accepted
        /// `bad-punch` / `bad-done`: will never get better. Keep the row, stop.
        case rejected(String)
        /// `forbidden`, `no-manual`, or an answer we can't read: try later.
        case retryLater
    }

    static func signoffOutcome(_ data: Data) -> SignoffOutcome {
        guard let answer = try? JSONDecoder().decode(ShiftSignoffAnswer.self, from: data) else {
            return .retryLater
        }
        if answer.ok == true { return .accepted }
        switch answer.reason {
        case "bad-punch", "bad-done": return .rejected(answer.reason ?? "")
        default: return .retryLater
        }
    }
}

// MARK: - The card's data

/// Everything the clock-out card shows for one punch, derived from the plan
/// and the two toggles.
nonisolated struct ShiftTasksBoard: Equatable {
    struct Row: Equatable, Identifiable {
        var task: ShiftTask
        /// Non-nil when the task was already done before this screen; such
        /// a row shows ticked and can't be unticked here.
        var done: ShiftTaskDone?
        /// Done, and this iPad's own tick for this punch (the run's
        /// `kioskTicked` or the local draft) on a run not signed off: the
        /// coordinator may take it back here.
        var mine = false
        var id: String { task.key }
    }

    var rows: [Row]
    /// The punch's own run was already signed off (on a phone).
    var signedOffElsewhere: Bool

    /// `draftKeys`: this punch's local mid-shift draft `doneKeys`.
    init(plan: ShiftPlan, punchID: UUID, employeeID: UUID? = nil, opened: Bool, closing: Bool, draftKeys: [String] = []) {
        let done = ShiftTasks.doneBy(plan: plan, punchID: punchID)
        let run = plan.run(for: punchID)
        let signedOff = run?.submittedAt != nil
        let ownTicks = Set(run?.kioskTicked ?? []).union(draftKeys)
        rows = ShiftTasks.applicable(plan.assigned, opened: opened, closing: closing, employeeID: employeeID)
            .map { task in
                let doneEntry = done[task.key]
                return Row(task: task, done: doneEntry,
                           mine: doneEntry != nil && !signedOff && ownTicks.contains(task.key))
            }
        signedOffElsewhere = signedOff
    }

    /// Keys this screen may send: ticked here and not already done.
    func tickedHere(_ ticked: Set<String>) -> [String] {
        rows.filter { $0.done == nil && ticked.contains($0.task.key) }.map(\.task.key)
    }

    /// The iPad's own earlier ticks taken back here.
    func untickedHere(_ unticked: Set<String>) -> [String] {
        rows.filter { $0.mine && unticked.contains($0.task.key) }.map(\.task.key)
    }

    /// A row of mine taken back here counts as open.
    func doneCount(ticked: Set<String>, unticked: Set<String> = []) -> Int {
        rows.filter { row in
            if row.done != nil { return !(row.mine && unticked.contains(row.task.key)) }
            return ticked.contains(row.task.key)
        }.count
    }

    func openCount(ticked: Set<String>, unticked: Set<String> = []) -> Int {
        rows.count - doneCount(ticked: ticked, unticked: unticked)
    }
}

/// Which part of the day a shift was. Nobody opens and closes in one
/// shift, so this is one choice, never two flags.
nonisolated enum ShiftPart: String, CaseIterable, Equatable, Sendable {
    case opening
    case midDay
    case closing

    /// From two flags; both set reads as closing.
    init(opened: Bool, closing: Bool) {
        self = closing ? .closing : (opened ? .opening : .midDay)
    }

    var opened: Bool { self == .opening }
    var closing: Bool { self == .closing }

    var label: String {
        switch self {
        case .opening: "Opening"
        case .midDay: "Mid-day"
        case .closing: "Closing"
        }
    }
}

/// What the coordinator has entered on the card so far.
struct ShiftTasksForm: Equatable {
    var part: ShiftPart = .midDay
    /// Set once they pick a part, so a late plan never overrides them.
    var partsChosen = false
    var ticked: Set<String> = []
    /// When each box was ticked by a tap on this screen. A box that arrives
    /// already done has no entry; unticking removes it.
    var tickedAt: [String: Date] = [:]
    /// The iPad's own earlier ticks taken back on this visit (rows the
    /// board marks `mine`).
    var unticked: Set<String> = []
    var note = ""

    var opened: Bool { part.opened }
    var closing: Bool { part.closing }

    /// A tap on a box: tick it now, or untick it and forget its time.
    mutating func toggle(_ key: String, at now: Date = Date()) {
        if ticked.contains(key) {
            ticked.remove(key)
            tickedAt[key] = nil
        } else {
            ticked.insert(key)
            tickedAt[key] = now
        }
    }

    /// A tap on a box of mine that arrived done: take it back, or keep it.
    mutating func toggleMine(_ key: String) {
        if unticked.contains(key) {
            unticked.remove(key)
        } else {
            unticked.insert(key)
        }
    }
}

// MARK: - Local defaults

extension ShiftTasks {
    /// Opened/closing defaults for `punch` at clock-out (never both), from
    /// the plan's run when it has one, else from the punches on this iPad.
    @MainActor
    static func defaultParts(for punch: PunchLog, plan: ShiftPlan?, in context: ModelContext, now: Date = Date())
        -> (opened: Bool, closing: Bool)
    {
        let coordinator = ShiftRole.coordinator.rawValue
        let open = FetchDescriptor<PunchLog>(
            predicate: #Predicate { $0.shiftRoleRaw == coordinator && $0.clockOutTime == nil }
        )
        let punchID = punch.id
        let others = ((try? context.fetch(open)) ?? []).filter { $0.id != punchID }.count
        return defaultParts(
            run: plan?.run(for: punchID),
            isEarliestCoordinatorToday: isEarliestCoordinatorToday(punch, in: context, now: now),
            otherCoordinatorsOnClock: others
        )
    }

    /// Is `punch` the first coordinator punch of the studio's day on this
    /// iPad?
    @MainActor
    static func isEarliestCoordinatorToday(_ punch: PunchLog, in context: ModelContext, now: Date = Date()) -> Bool {
        let coordinator = ShiftRole.coordinator.rawValue
        let startOfDay = chicagoCalendar.startOfDay(for: now)
        var today = FetchDescriptor<PunchLog>(
            predicate: #Predicate { $0.shiftRoleRaw == coordinator && $0.clockInTime >= startOfDay },
            sortBy: [SortDescriptor(\.clockInTime)]
        )
        today.fetchLimit = 1
        return ((try? context.fetch(today)) ?? []).first?.id == punch.id
    }

    /// Clock-in: do opening tasks apply to `punch`? See `opensAtClockIn`.
    @MainActor
    static func opensAtClockIn(_ punch: PunchLog, plan: ShiftPlan?, in context: ModelContext, now: Date = Date()) -> Bool {
        opensAtClockIn(
            run: plan?.run(for: punch.id),
            isEarliestCoordinatorToday: isEarliestCoordinatorToday(punch, in: context, now: now)
        )
    }
}

extension ShiftTasks {
    /// `plan` with the iPad's own sign-off rows laid over it (see
    /// `overlay`). Rejected rows are left out.
    @MainActor
    static func overlay(_ plan: ShiftPlan?, signoffs: [ShiftSignoff]) -> ShiftPlan? {
        guard let plan else { return nil }
        return overlay(plan, local: signoffs.filter { $0.rejectedReason == nil }.map(\.localTicks))
    }
}

// MARK: - Cache on disk

/// The last good plan, kept as one JSON file in Application Support so a
/// relaunch while offline still has it. A missing or unreadable file is
/// simply "no plan".
final class ShiftPlanStore {
    static var liveURL: URL? {
        try? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "shift-plan.json")
    }

    private let url: URL?
    private(set) var plan: ShiftPlan?

    /// `url` nil keeps the plan in memory only (self-test).
    init(url: URL?) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url) {
            plan = try? JSONDecoder().decode(ShiftPlan.self, from: data)
        }
    }

    func save(_ plan: ShiftPlan) {
        self.plan = plan
        guard let url, let data = try? JSONEncoder().encode(plan) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
