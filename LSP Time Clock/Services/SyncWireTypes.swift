import Foundation

// MARK: - Table names

nonisolated enum SupabaseTable {
    static let employees = "timeclock_employees"
    static let punches = "timeclock_punches"
    static let messages = "timeclock_messages"
    static let receipts = "timeclock_message_receipts"
    static let kioskStatus = "timeclock_kiosk_status"
    /// Pseudo-table name used only for quarantine bookkeeping of
    /// tombstone PATCHes.
    static let deletions = "deletions"
}

/// Postgres functions the kiosk calls through `rest/v1/rpc/…`.
nonisolated enum SupabaseRPC {
    static let shiftPlan = "studio_ops_kiosk_plan"
    static let shiftSignoff = "studio_ops_kiosk_signoff"
    /// Mid-shift save: ticks (and takes back the iPad's own ticks) without
    /// signing the shift off.
    static let shiftTick = "studio_ops_kiosk_tick"
}

// MARK: - Inbound rows
//
// Every field except the primary key is optional. PostgREST will happily
// hand back a null a check constraint was supposed to prevent, and a single
// unexpected null must degrade to "skip this field" rather than "abort the
// whole sync".

nonisolated struct RemoteEmployee: Decodable, Sendable {
    let id: UUID
    let rfidTag: String?
    let firstName: String?
    let lastName: String?
    let email: String?
    let pin: String?
    let jobTitle: String?
    let profileRole: String?
    let isActive: Bool?
    let createdAt: Date?
    let updatedAt: Date?
    let deletedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case rfidTag = "rfid_tag"
        case firstName = "first_name"
        case lastName = "last_name"
        case email
        case pin
        case jobTitle = "job_title"
        case profileRole = "profile_role"
        case isActive = "is_active"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }
}

nonisolated struct RemotePunch: Decodable, Sendable {
    let id: UUID
    let employeeID: UUID?
    let clockInAt: Date?
    let clockOutAt: Date?
    let wasForcedOut: Bool?
    let shiftRole: String?
    let scheduledClasses: Int?
    let actualClassesTaught: Int?
    let source: String?
    let note: String?
    let updatedAt: Date?
    let deletedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case employeeID = "employee_id"
        case clockInAt = "clock_in_at"
        case clockOutAt = "clock_out_at"
        case wasForcedOut = "was_forced_out"
        case shiftRole = "shift_role"
        case scheduledClasses = "scheduled_classes"
        case actualClassesTaught = "actual_classes_taught"
        case source
        case note
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }
}

nonisolated struct RemoteMessage: Decodable, Sendable {
    let id: UUID
    let title: String?
    let body: String?
    let audience: String?
    let employeeID: UUID?
    let startsOn: Date?
    let endsOn: Date?
    let isActive: Bool?
    let sortOrder: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case body
        case audience
        case employeeID = "employee_id"
        case startsOn = "starts_on"
        case endsOn = "ends_on"
        case isActive = "is_active"
        case sortOrder = "sort_order"
    }
}

// MARK: - Outbound rows

nonisolated struct EmployeePush: Encodable, Sendable {
    let id: UUID
    let rfidTag: String
    let firstName: String
    let lastName: String
    let email: String
    let pin: String
    let jobTitle: String
    let profileRole: String
    let isActive: Bool
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case rfidTag = "rfid_tag"
        case firstName = "first_name"
        case lastName = "last_name"
        case email
        case pin
        case jobTitle = "job_title"
        case profileRole = "profile_role"
        case isActive = "is_active"
        case createdAt = "created_at"
    }
}

nonisolated struct PunchPush: Encodable, Sendable {
    let id: UUID
    let employeeID: UUID
    let clockInAt: Date
    let clockOutAt: Date?
    let wasForcedOut: Bool
    let shiftRole: String
    let scheduledClasses: Int
    let actualClassesTaught: Int
    let source: String
    let note: String
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case employeeID = "employee_id"
        case clockInAt = "clock_in_at"
        case clockOutAt = "clock_out_at"
        case wasForcedOut = "was_forced_out"
        case shiftRole = "shift_role"
        case scheduledClasses = "scheduled_classes"
        case actualClassesTaught = "actual_classes_taught"
        case source
        case note
        case createdAt = "created_at"
    }

    /// Hand-written so `clock_out_at` is emitted as an explicit `null`
    /// rather than omitted. A merge-duplicates upsert only writes the
    /// columns present in the payload, so relying on the synthesized
    /// `encodeIfPresent` would make "admin re-opened this shift" silently
    /// un-pushable.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(employeeID, forKey: .employeeID)
        try container.encode(clockInAt, forKey: .clockInAt)
        try container.encode(clockOutAt, forKey: .clockOutAt)
        try container.encode(wasForcedOut, forKey: .wasForcedOut)
        try container.encode(shiftRole, forKey: .shiftRole)
        try container.encode(scheduledClasses, forKey: .scheduledClasses)
        try container.encode(actualClassesTaught, forKey: .actualClassesTaught)
        try container.encode(source, forKey: .source)
        try container.encode(note, forKey: .note)
        try container.encode(createdAt, forKey: .createdAt)
    }
}

nonisolated struct ReceiptPush: Encodable, Sendable {
    let id: UUID
    let messageID: UUID
    let employeeID: UUID
    let punchID: UUID?
    let seenAt: Date
    let acknowledgedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case messageID = "message_id"
        case employeeID = "employee_id"
        case punchID = "punch_id"
        case seenAt = "seen_at"
        case acknowledgedAt = "acknowledged_at"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(messageID, forKey: .messageID)
        try container.encode(employeeID, forKey: .employeeID)
        try container.encode(punchID, forKey: .punchID)
        try container.encode(seenAt, forKey: .seenAt)
        // Written unconditionally (null included) rather than
        // `encodeIfPresent`: the push is a whole-row upsert, so omitting the
        // key on a not-yet-acknowledged receipt would leave whatever the
        // server already had in that column.
        try container.encode(acknowledgedAt, forKey: .acknowledgedAt)
    }
}

nonisolated struct TombstonePush: Encodable, Sendable {
    let deletedAt: Date

    enum CodingKeys: String, CodingKey {
        case deletedAt = "deleted_at"
    }
}

nonisolated struct KioskStatusPush: Encodable, Sendable {
    let id: String
    let lastSeenAt: Date
    let appVersion: String
    let pendingPush: Int
    let detail: Detail

    enum CodingKeys: String, CodingKey {
        case id
        case lastSeenAt = "last_seen_at"
        case appVersion = "app_version"
        case pendingPush = "pending_push"
        case detail
    }

    /// Free-form `jsonb`. The first five keys predate this build and are
    /// kept verbatim for the portal; everything after is additive.
    nonisolated struct Detail: Encodable, Sendable {
        let employees: Int
        let punches: Int
        let receipts: Int
        let deletions: Int
        let lastError: String?

        let runOutcome: String
        let failingStage: String?
        let lastErrorAt: Date?
        let consecutiveFailures: Int
        let lastSuccessAt: Date?
        let oldestPendingAt: Date?
        let oldestPendingAgeSeconds: Int?
        let orphanPunches: Int
        let quarantined: Int
        let rfidConflicts: Int
        let skippedRows: Int
        let deviceLabel: String
        let deviceModel: String
        let osVersion: String
        let credentialStorage: String

        enum CodingKeys: String, CodingKey {
            case employees, punches, receipts, deletions
            case lastError = "last_error"
            case runOutcome = "run_outcome"
            case failingStage = "failing_stage"
            case lastErrorAt = "last_error_at"
            case consecutiveFailures = "consecutive_failures"
            case lastSuccessAt = "last_success_at"
            case oldestPendingAt = "oldest_pending_at"
            case oldestPendingAgeSeconds = "oldest_pending_age_s"
            case orphanPunches = "orphan_punches"
            case quarantined
            case rfidConflicts = "rfid_conflicts"
            case skippedRows = "skipped_rows"
            case deviceLabel = "device_label"
            case deviceModel = "device_model"
            case osVersion = "os_version"
            case credentialStorage = "credential_storage"
        }

        /// Explicit nulls: `detail` is replaced wholesale, and a missing
        /// `last_error` key would read the same as "no error" anyway, but an
        /// explicit null makes the payload self-describing for the portal.
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(employees, forKey: .employees)
            try c.encode(punches, forKey: .punches)
            try c.encode(receipts, forKey: .receipts)
            try c.encode(deletions, forKey: .deletions)
            try c.encode(lastError, forKey: .lastError)
            try c.encode(runOutcome, forKey: .runOutcome)
            try c.encode(failingStage, forKey: .failingStage)
            try c.encode(lastErrorAt, forKey: .lastErrorAt)
            try c.encode(consecutiveFailures, forKey: .consecutiveFailures)
            try c.encode(lastSuccessAt, forKey: .lastSuccessAt)
            try c.encode(oldestPendingAt, forKey: .oldestPendingAt)
            try c.encode(oldestPendingAgeSeconds, forKey: .oldestPendingAgeSeconds)
            try c.encode(orphanPunches, forKey: .orphanPunches)
            try c.encode(quarantined, forKey: .quarantined)
            try c.encode(rfidConflicts, forKey: .rfidConflicts)
            try c.encode(skippedRows, forKey: .skippedRows)
            try c.encode(deviceLabel, forKey: .deviceLabel)
            try c.encode(deviceModel, forKey: .deviceModel)
            try c.encode(osVersion, forKey: .osVersion)
            try c.encode(credentialStorage, forKey: .credentialStorage)
        }
    }
}

// MARK: - Shift tasks (studio ops kiosk RPCs)
//
// Decoded field by field with `try?`: these functions live in another
// repo's migration, and an answer this build doesn't expect must read as
// "no plan", never as a crash or a failed sync.

nonisolated private extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }
}

/// `studio_ops_kiosk_plan` answer.
nonisolated struct ShiftPlanWire: Decodable {
    var ok: Bool?
    var today: String?
    var assigned: [Lenient<AssignedTask>]?
    var day: [Lenient<DoneEntry>]?
    var runs: [Lenient<Run>]?

    enum CodingKeys: String, CodingKey {
        case ok, today, assigned, day, runs
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.lenient(Bool.self, .ok)
        today = c.lenient(String.self, .today)
        assigned = c.lenient([Lenient<AssignedTask>].self, .assigned)
        day = c.lenient([Lenient<DoneEntry>].self, .day)
        runs = c.lenient([Lenient<Run>].self, .runs)
    }

    nonisolated struct AssignedTask: Decodable {
        var key: String?
        var text: String?
        var note: String?
        var time: String?
        var when: String?
        /// False for an older answer with no `when` key at all.
        var hasWhen: Bool
        var part: String?
        var groupTitle: String?
        /// Null or absent: the task is for anyone.
        var employeeID: String?

        enum CodingKeys: String, CodingKey {
            case key, text, note, time, when, part
            case groupTitle = "group_title"
            case employeeID = "employee_id"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = c.lenient(String.self, .key)
            text = c.lenient(String.self, .text)
            note = c.lenient(String.self, .note)
            time = c.lenient(String.self, .time)
            when = c.lenient(String.self, .when)
            hasWhen = c.contains(.when)
            part = c.lenient(String.self, .part)
            groupTitle = c.lenient(String.self, .groupTitle)
            employeeID = c.lenient(String.self, .employeeID)
        }
    }

    nonisolated struct DoneEntry: Decodable {
        var key: String?
        var name: String?
        var at: String?

        enum CodingKeys: String, CodingKey { case key, name, at }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = c.lenient(String.self, .key)
            name = c.lenient(String.self, .name)
            at = c.lenient(String.self, .at)
        }
    }

    nonisolated struct Run: Decodable {
        var punchID: String?
        var parts: [Lenient<String>]?
        var ticked: [Lenient<String>]?
        var submittedAt: String?
        /// Key to ISO time; absent from older answers.
        var ticks: [String: Lenient<String>]?
        /// Keys the iPad ticked (and may take back); absent from older answers.
        var kioskTicked: [Lenient<String>]?

        enum CodingKeys: String, CodingKey {
            case parts, ticked, ticks
            case punchID = "punch_id"
            case submittedAt = "submitted_at"
            case kioskTicked = "kiosk_ticked"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            punchID = c.lenient(String.self, .punchID)
            parts = c.lenient([Lenient<String>].self, .parts)
            ticked = c.lenient([Lenient<String>].self, .ticked)
            submittedAt = c.lenient(String.self, .submittedAt)
            ticks = c.lenient([String: Lenient<String>].self, .ticks)
            kioskTicked = c.lenient([Lenient<String>].self, .kioskTicked)
        }
    }
}

nonisolated struct ShiftPlanParams: Encodable, Sendable {
    let slug: String

    enum CodingKeys: String, CodingKey {
        case slug = "p_slug"
    }
}

/// `studio_ops_kiosk_signoff` parameters. The first seven keys are always
/// sent (nulls included): PostgREST picks the function by its argument
/// list. `p_done_at` is optional on the server and only sent when some box
/// was ticked on the kiosk, so a sign-off without tick times is
/// byte-for-byte the request it always was. Mid-shift saves go through
/// `ShiftTickParams` instead; this request never changes for them.
nonisolated struct ShiftSignoffParams: Encodable, Sendable {
    let slug: String
    let punchID: UUID
    let opened: Bool
    let closing: Bool
    let done: [String]
    let skipNote: String?
    let at: Date
    /// Tick time per key; only keys in `done` are ever sent.
    var doneAt: [String: Date] = [:]

    /// `p_done_at` as sent (see `ShiftDoneAtWire`).
    var doneAtWire: [String: String]? { ShiftDoneAtWire.encode(doneAt, done: done) }

    enum CodingKeys: String, CodingKey {
        case slug = "p_slug"
        case punchID = "p_punch_id"
        case opened = "p_opened"
        case closing = "p_closing"
        case done = "p_done"
        case skipNote = "p_skip_note"
        case at = "p_at"
        case doneAt = "p_done_at"
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(slug, forKey: .slug)
        try c.encode(punchID.uuidString.lowercased(), forKey: .punchID)
        try c.encode(opened, forKey: .opened)
        try c.encode(closing, forKey: .closing)
        try c.encode(done, forKey: .done)
        try c.encode(skipNote, forKey: .skipNote)
        try c.encode(at, forKey: .at)
        if let doneAtWire {
            try c.encode(doneAtWire, forKey: .doneAt)
        }
    }
}

/// `p_done_at`, shared by the sign-off and the mid-shift save: key to ISO
/// 8601 UTC with fractional seconds, only for keys in `done`; nil (the
/// argument is left out) when nothing is left.
nonisolated enum ShiftDoneAtWire {
    static func encode(_ doneAt: [String: Date], done: [String]) -> [String: String]? {
        let sent = Set(done)
        var wire: [String: String] = [:]
        for (key, date) in doneAt where sent.contains(key) {
            wire[key] = SupabaseDate.string(from: date)
        }
        return wire.isEmpty ? nil : wire
    }
}

/// `studio_ops_kiosk_tick` parameters: a mid-shift save. `p_done` is always
/// sent (it may be empty); `p_undone` and `p_done_at` only when they have
/// something in them. Done and undone never share a key.
nonisolated struct ShiftTickParams: Encodable, Sendable {
    let slug: String
    let punchID: UUID
    let done: [String]
    let undone: [String]
    let at: Date
    let doneAt: [String: Date]

    init(slug: String, punchID: UUID, done: [String], undone: [String], at: Date, doneAt: [String: Date] = [:]) {
        self.slug = slug
        self.punchID = punchID
        self.done = done
        let ticked = Set(done)
        self.undone = undone.filter { !ticked.contains($0) }
        self.at = at
        self.doneAt = doneAt
    }

    var doneAtWire: [String: String]? { ShiftDoneAtWire.encode(doneAt, done: done) }

    enum CodingKeys: String, CodingKey {
        case slug = "p_slug"
        case punchID = "p_punch_id"
        case done = "p_done"
        case undone = "p_undone"
        case at = "p_at"
        case doneAt = "p_done_at"
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(slug, forKey: .slug)
        try c.encode(punchID.uuidString.lowercased(), forKey: .punchID)
        try c.encode(done, forKey: .done)
        if !undone.isEmpty {
            try c.encode(undone, forKey: .undone)
        }
        try c.encode(at, forKey: .at)
        if let doneAtWire {
            try c.encode(doneAtWire, forKey: .doneAt)
        }
    }
}

/// `studio_ops_kiosk_tick` answer, read leniently.
nonisolated struct ShiftTickAnswer: Decodable, Sendable {
    var ok: Bool?
    var reason: String?
    var runID: String?
    var submitted: Bool?
    var ticks: [String: Lenient<String>]?
    var kioskTicked: [Lenient<String>]?

    enum CodingKeys: String, CodingKey {
        case ok, reason, submitted, ticks
        case runID = "run_id"
        case kioskTicked = "kiosk_ticked"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.lenient(Bool.self, .ok)
        reason = c.lenient(String.self, .reason)
        runID = c.lenient(String.self, .runID)
        submitted = c.lenient(Bool.self, .submitted)
        ticks = c.lenient([String: Lenient<String>].self, .ticks)
        kioskTicked = c.lenient([Lenient<String>].self, .kioskTicked)
    }
}

/// `studio_ops_kiosk_signoff` answer; only the verdict matters here.
nonisolated struct ShiftSignoffAnswer: Decodable, Sendable {
    var ok: Bool?
    var reason: String?

    enum CodingKeys: String, CodingKey { case ok, reason }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.lenient(Bool.self, .ok)
        reason = c.lenient(String.self, .reason)
    }
}
