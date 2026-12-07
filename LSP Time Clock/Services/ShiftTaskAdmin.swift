import Foundation

// MARK: - Shift Tasks editor: models and decoding
//
// The admin area's Shift Tasks editor reads and writes the same
// `studio_ops_assignments` rows as the website's admin portal, through the
// RPCs in the website repo's `src/lib/opsManual/README.md` ("Assignments",
// "Dashboard RPCs", "Kiosk admin"). Nothing here is stored on the iPad: the
// database is the copy of record and the last list is kept in memory only.
//
// Everything in this file and its siblings (`ShiftTaskAdmin+Days`,
// `+Wording`, `+Form`, `ShiftTaskAdminPlanner`) is a pure value or function:
// no SwiftUI, no network, no singletons. The spec is
// `docs/shift-checklist-admin-spec.md`.

/// Namespace for the editor's pure rules.
nonisolated enum ShiftAdmin {
    /// Longest own task, in characters.
    static let textLimit = 200
    /// Longest note, in characters.
    static let noteLimit = 80
    /// Most assignments one slug may hold.
    static let rowLimit = 300
    /// Recent changes read per page.
    static let historyPage = 50
}

// MARK: - JSON sent to the server

/// A JSON value, so a payload holds exactly the keys the contract documents
/// and a null goes out as a null.
nonisolated enum ShiftJSON: Encodable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case string(String)
    case array([ShiftJSON])
    case object([String: ShiftJSON])

    /// `.string` for a value, `.null` for nil.
    static func optional(_ value: String?) -> ShiftJSON {
        value.map { .string($0) } ?? .null
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var isNull: Bool { self == .null }
}

// MARK: - Rows and answers

/// How an assignment repeats.
nonisolated enum ShiftRepeat: String, CaseIterable, Equatable, Sendable {
    case once
    case weekly
    case daily
}

/// One stored assignment, as every RPC answers it.
nonisolated struct ShiftAssignment: Equatable, Sendable, Identifiable {
    /// Lower case UUID string.
    var id: String
    /// A manual task's id, or nil for the lead's own words.
    var taskID: String? = nil
    /// The lead's own words, or nil for a manual task.
    var text: String? = nil
    /// "opening", "closing", or nil for every shift.
    var shift: String? = nil
    var repeats: ShiftRepeat = .once
    /// "YYYY-MM-DD", one-day rows only.
    var onDate: String? = nil
    /// ISO weekdays (1 is Monday), weekly rows only. Sorted and unique.
    var weekdays: [Int] = []
    var startsOn: String? = nil
    var endsOn: String? = nil
    /// Sorted "YYYY-MM-DD" days the row is left out.
    var skipDates: [String] = []
    /// "HH:MM" or nil.
    var atTime: String? = nil
    var note: String? = nil
    /// Lower case UUID string, or nil for any coordinator.
    var employeeID: String? = nil
    /// Read only: the person's full name from the time clock.
    var employeeName: String? = nil
    var createdAt: String? = nil
    /// Kept exactly as it arrived, never through a `Date`: it goes back
    /// unchanged as `if_updated_at`.
    var updatedAt: String? = nil
    var updatedByName: String? = nil

    var isRepeating: Bool { repeats != .once }
}

/// Who ticked a day's item, and when.
nonisolated struct ShiftDone: Equatable, Sendable {
    /// Already short, "Ana R.".
    var name: String?
    /// The raw time string.
    var at: String
    var atDate: Date? { SupabaseDate.parse(at) }
}

/// One item of a day's resolved list, in the server's order.
nonisolated struct ShiftDayItem: Equatable, Sendable, Identifiable {
    /// The assignment id.
    var key: String
    var taskID: String? = nil
    var text: String
    var note: String? = nil
    /// "HH:MM" or nil.
    var time: String? = nil
    /// "opening", "closing", or nil for every shift.
    var when: String? = nil
    var repeats: ShiftRepeat? = nil
    /// The manual part ("opening", "shift", "cleaning", "weekly", "closing") or "assigned".
    var part: String? = nil
    var groupID: String? = nil
    var groupTitle: String? = nil
    var employeeID: String? = nil
    var done: ShiftDone? = nil

    var id: String { key }
    var assignmentID: String { key }
}

/// Someone a task can be for.
nonisolated struct ShiftCoordinator: Equatable, Sendable, Identifiable {
    /// Lower case UUID string.
    var id: String
    var name: String
}

/// A manual task that can be assigned.
nonisolated struct ShiftLibraryTask: Equatable, Sendable, Identifiable {
    var id: String
    var text: String
}

/// One tasks block of the manual, in the portal's "Pick from the manual" order.
nonisolated struct ShiftLibraryGroup: Equatable, Sendable, Identifiable {
    /// The block's id, "" when it has none.
    var groupID: String
    var title: String
    var part: String
    var tasks: [ShiftLibraryTask]
    /// Position in the answer, so two blocks without an id stay apart.
    var position: Int = 0

    var id: String { "\(position):\(groupID)" }
}

/// Who a scanned badge belongs to, from `studio_ops_editor_check`.
nonisolated struct ShiftEditorIdentity: Equatable, Sendable {
    var id: String
    /// The badge holder's full name.
    var name: String
}

/// One entry of the change log, newest first.
nonisolated struct ShiftHistoryEntry: Equatable, Sendable, Identifiable {
    var id: Int64
    /// Raw time string.
    var at: String
    /// The badge holder's or the account's name; nil for a script.
    var by: String?
    /// "web", "kiosk" or "system".
    var via: String
    /// "added", "removed", "changed", "skipped" or "unskipped".
    var action: String
    var title: String
    var dates: [String]
}

/// `studio_ops_assign_list` for one week.
nonisolated struct ShiftAssignList: Equatable, Sendable {
    /// The server's Chicago date.
    var today: String
    /// Every row of the slug, oldest first.
    var assignments: [ShiftAssignment]
    /// One resolved list per date of the range.
    var days: [String: [ShiftDayItem]]
    var coordinators: [ShiftCoordinator]

    func row(_ id: String) -> ShiftAssignment? {
        assignments.first { $0.id == id }
    }
}

// MARK: - Refusals and failures

/// Every reason the server gives for an `ok: false`.
nonisolated enum ShiftAdminReason: Equatable, Sendable {
    case forbidden
    case badgeRequired
    case notEditor
    case noManual
    case badRange
    case badAssignment
    case badTask
    case badEmployee
    case notFound
    case changed
    case tooMany
    case unknown(String)

    init(_ raw: String) {
        switch raw {
        case "forbidden": self = .forbidden
        case "badge-required": self = .badgeRequired
        case "not-editor": self = .notEditor
        case "no-manual": self = .noManual
        case "bad-range": self = .badRange
        case "bad-assignment": self = .badAssignment
        case "bad-task": self = .badTask
        case "bad-employee": self = .badEmployee
        case "not-found": self = .notFound
        case "changed": self = .changed
        case "too-many": self = .tooMany
        default: self = .unknown(raw)
        }
    }

    var raw: String {
        switch self {
        case .forbidden: return "forbidden"
        case .badgeRequired: return "badge-required"
        case .notEditor: return "not-editor"
        case .noManual: return "no-manual"
        case .badRange: return "bad-range"
        case .badAssignment: return "bad-assignment"
        case .badTask: return "bad-task"
        case .badEmployee: return "bad-employee"
        case .notFound: return "not-found"
        case .changed: return "changed"
        case .tooMany: return "too-many"
        case .unknown(let raw): return raw
        }
    }

    /// The badge was not accepted (`not-editor`, or `badge-required`).
    var isBadgeRefusal: Bool { self == .notEditor || self == .badgeRequired }
}

/// The one error type every backend call throws.
nonisolated enum ShiftAdminError: Error, Equatable, Sendable {
    /// The server answered `ok: false`. `latest` is the row as stored now,
    /// sent with `changed`.
    case refused(ShiftAdminReason, latest: ShiftAssignment?)
    /// HTTP 404 with PostgREST code `PGRST202`: the functions are not on
    /// the database yet.
    case notSwitchedOn
    /// No connection, or a read that timed out. Nothing was written.
    case noConnection
    /// A write whose answer never came (the connection dropped or the call
    /// timed out): it may or may not have been saved.
    case cannotTellIfSaved
    /// Cloud Sync is not set up on this iPad.
    case notConfigured
    /// A write was asked to go out without a badge. Nothing was sent.
    case missingBadge
    /// Any other answer: an HTTP error or something that does not read as
    /// the contract's shape. Status 0 when there was no HTTP status.
    case unexpected(status: Int)

    var reason: ShiftAdminReason? {
        if case .refused(let reason, _) = self { return reason }
        return nil
    }
}

// MARK: - Lenient decoding
//
// Unknown keys are ignored, a missing optional key is fine, and a value of
// the wrong type is read as missing rather than failing the whole answer. A
// row without what it cannot do without (an id, a known repeat) is left out.

nonisolated enum ShiftAdminDecode {

    /// What a raw answer says.
    enum Answer<Value> {
        case ok(Value)
        case refused(ShiftAdminReason, latest: ShiftAssignment?)
        /// Not the contract's shape (junk, an HTML page, an empty body).
        case unreadable
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any]
    }

    /// Splits an answer into ok, refused or unreadable, and reads an ok one
    /// with `read`. An ok answer `read` cannot use is unreadable.
    static func answer<Value>(_ data: Data, _ read: ([String: Any]) -> Value?) -> Answer<Value> {
        guard let root = object(data) else { return .unreadable }
        if root["ok"] as? Bool == true {
            guard let value = read(root) else { return .unreadable }
            return .ok(value)
        }
        guard let reason = string(root["reason"]), !reason.isEmpty else { return .unreadable }
        return .refused(ShiftAdminReason(reason), latest: assignment(root["assignment"]))
    }

    // MARK: Answers

    static func list(_ data: Data, fallbackToday: String) -> Answer<ShiftAssignList> {
        answer(data) { root in
            let today = ShiftAdmin.cleanDate(string(root["today"])) ?? fallbackToday
            let rows = (root["assignments"] as? [Any] ?? []).compactMap(assignment)
            var days: [String: [ShiftDayItem]] = [:]
            for (date, list) in root["days"] as? [String: Any] ?? [:] {
                guard let date = ShiftAdmin.cleanDate(date) else { continue }
                days[date] = (list as? [Any] ?? []).compactMap(dayItem)
            }
            let coordinators = (root["coordinators"] as? [Any] ?? []).compactMap(coordinator)
            return ShiftAssignList(today: today, assignments: rows, days: days, coordinators: coordinators)
        }
    }

    static func library(_ data: Data) -> Answer<[ShiftLibraryGroup]> {
        answer(data) { root in
            var groups: [ShiftLibraryGroup] = []
            for raw in root["groups"] as? [Any] ?? [] {
                guard let group = raw as? [String: Any] else { continue }
                let tasks = (group["tasks"] as? [Any] ?? []).compactMap { raw -> ShiftLibraryTask? in
                    guard let task = raw as? [String: Any],
                          let id = string(task["id"]), !id.isEmpty,
                          let text = string(task["text"]), !text.trimmed.isEmpty else { return nil }
                    return ShiftLibraryTask(id: id, text: text)
                }
                guard !tasks.isEmpty else { continue }
                groups.append(ShiftLibraryGroup(
                    groupID: string(group["id"]) ?? "",
                    title: string(group["title"]) ?? "",
                    part: string(group["part"]) ?? "",
                    tasks: tasks,
                    position: groups.count
                ))
            }
            return groups
        }
    }

    static func history(_ data: Data) -> Answer<[ShiftHistoryEntry]> {
        answer(data) { root in
            (root["entries"] as? [Any] ?? []).compactMap { raw -> ShiftHistoryEntry? in
                guard let entry = raw as? [String: Any], let id = int64(entry["id"]) else { return nil }
                return ShiftHistoryEntry(
                    id: id,
                    at: string(entry["at"]) ?? "",
                    by: string(entry["by"]),
                    via: string(entry["via"]) ?? "",
                    action: string(entry["action"]) ?? "changed",
                    title: string(entry["title"]) ?? "",
                    dates: (entry["dates"] as? [Any] ?? []).compactMap { ShiftAdmin.cleanDate(string($0)) }
                )
            }
        }
    }

    static func editor(_ data: Data) -> Answer<ShiftEditorIdentity> {
        answer(data) { root in
            ShiftEditorIdentity(id: string(root["id"])?.lowercased() ?? "", name: string(root["name"])?.trimmed ?? "")
        }
    }

    /// `assign_save`, `assign_skip` and `assign_override`: the row the
    /// answer carries (the new one-day row for an override), nil when it
    /// cannot be read. The save happened either way.
    static func written(_ data: Data) -> Answer<ShiftAssignment?> {
        answer(data) { root in .some(assignment(root["assignment"])) }
    }

    /// `assign_delete`.
    static func deleted(_ data: Data) -> Answer<Bool> {
        answer(data) { _ in true }
    }

    // MARK: Pieces

    static func assignment(_ raw: Any?) -> ShiftAssignment? {
        guard let row = raw as? [String: Any],
              let id = string(row["id"])?.lowercased(), !id.isEmpty,
              let repeats = string(row["repeat"]).flatMap(ShiftRepeat.init(rawValue:)) else { return nil }
        let weekdays = (row["weekdays"] as? [Any] ?? []).compactMap(int).filter { (1...7).contains($0) }
        return ShiftAssignment(
            id: id,
            taskID: string(row["task_id"]),
            text: string(row["text"]),
            shift: shiftValue(string(row["shift"])),
            repeats: repeats,
            onDate: ShiftAdmin.cleanDate(string(row["on_date"])),
            weekdays: Array(Set(weekdays)).sorted(),
            startsOn: ShiftAdmin.cleanDate(string(row["starts_on"])),
            endsOn: ShiftAdmin.cleanDate(string(row["ends_on"])),
            skipDates: Array(Set((row["skip_dates"] as? [Any] ?? []).compactMap { ShiftAdmin.cleanDate(string($0)) })).sorted(),
            atTime: clock(string(row["at_time"])),
            note: string(row["note"]).flatMap { $0.trimmed.isEmpty ? nil : $0 },
            employeeID: string(row["employee_id"]).flatMap { $0.isEmpty ? nil : $0.lowercased() },
            employeeName: string(row["employee_name"]),
            createdAt: string(row["created_at"]),
            updatedAt: string(row["updated_at"]),
            updatedByName: string(row["updated_by_name"])
        )
    }

    static func dayItem(_ raw: Any?) -> ShiftDayItem? {
        guard let item = raw as? [String: Any],
              let key = string(item["key"] ?? item["assignment_id"])?.lowercased(), !key.isEmpty,
              let text = string(item["text"]) else { return nil }
        var done: ShiftDone?
        if let entry = item["done"] as? [String: Any], let at = string(entry["at"]), !at.isEmpty {
            done = ShiftDone(name: string(entry["name"]), at: at)
        }
        // An older answer without `when` falls back to the part.
        let part = string(item["part"])
        let when: String? = item.keys.contains("when")
            ? shiftValue(string(item["when"]))
            : shiftValue(part)
        return ShiftDayItem(
            key: key,
            taskID: string(item["task_id"]),
            text: text,
            note: string(item["note"]).flatMap { $0.trimmed.isEmpty ? nil : $0 },
            time: clock(string(item["time"])),
            when: when,
            repeats: string(item["repeat"]).flatMap(ShiftRepeat.init(rawValue:)),
            part: part,
            groupID: string(item["group_id"]),
            groupTitle: string(item["group_title"]),
            employeeID: string(item["employee_id"]).flatMap { $0.isEmpty ? nil : $0.lowercased() },
            done: done
        )
    }

    static func coordinator(_ raw: Any?) -> ShiftCoordinator? {
        guard let row = raw as? [String: Any], let id = string(row["id"])?.lowercased(), !id.isEmpty else { return nil }
        return ShiftCoordinator(id: id, name: string(row["name"])?.trimmed ?? "")
    }

    static func string(_ raw: Any?) -> String? {
        raw as? String
    }

    static func int(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text) }
        return nil
    }

    static func int64(_ raw: Any?) -> Int64? {
        if let number = raw as? NSNumber { return number.int64Value }
        if let text = raw as? String { return Int64(text) }
        return nil
    }

    /// "opening" or "closing", else nil.
    static func shiftValue(_ raw: String?) -> String? {
        raw == "opening" || raw == "closing" ? raw : nil
    }

    /// "HH:MM" from "HH:MM" or "HH:MM:SS", else nil.
    static func clock(_ raw: String?) -> String? {
        guard let raw, ShiftTasks.displayTime(raw) != nil else { return nil }
        let parts = raw.split(separator: ":")
        guard parts.count >= 2, parts[0].count == 2, parts[1].count == 2 else { return nil }
        return "\(parts[0]):\(parts[1])"
    }
}

nonisolated extension String {
    /// Trimmed of spaces and new lines.
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
