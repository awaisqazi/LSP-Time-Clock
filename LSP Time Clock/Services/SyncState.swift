import Foundation
import Observation

// MARK: - Persisted value types
//
// All sync bookkeeping lives outside SwiftData (no schema change on a store
// with live payroll data): one JSON blob in UserDefaults, owned by
// `SyncStateStore`. Every type here decodes leniently so a future build's
// extra fields — or a corrupted blob — degrade to defaults, never a crash.

/// Position of the last row of a table that was applied *and saved*, in
/// the pull's (updated_at, id) keyset order.
nonisolated struct PullWatermark: Codable, Sendable, Equatable {
    /// Verbatim server `updated_at` (microsecond precision).
    var raw: String
    var id: UUID
    /// Millisecond-precision convenience copy for display and age checks.
    var date: Date
    /// True once a pull has *started reading* at least `pullOverlap` (plus
    /// margin) after `date` by the server's clock. From then on every
    /// transaction stamped at or before the watermark had committed before
    /// a read that covered it, so later pulls can start strictly after the
    /// watermark with no overlap. nil/false = keep the overlap.
    var settled: Bool?

    init(raw: String, id: UUID) {
        self.raw = raw
        self.id = id
        self.date = SupabaseDate.parse(raw) ?? Date(timeIntervalSince1970: 0)
        self.settled = nil
    }

    /// Keyset comparison: (updated_at, id), exactly the order PostgREST
    /// returns rows in. Postgres compares uuids bytewise, which matches the
    /// lowercase hex string order.
    func isAfter(_ other: PullWatermark?) -> Bool {
        guard let other else { return true }
        let mine = SupabaseDate.microseconds(raw) ?? 0
        let theirs = SupabaseDate.microseconds(other.raw) ?? 0
        if mine != theirs { return mine > theirs }
        return id.uuidString.lowercased() > other.id.uuidString.lowercased()
    }
}

nonisolated enum SyncStage: String, Codable, Sendable, CaseIterable {
    case auth
    case pushDeletions = "push.deletions"
    case pushEmployees = "push.employees"
    case pushPunches = "push.punches"
    case pushReceipts = "push.receipts"
    case quarantineRetry = "push.quarantine-retry"
    case pullEmployees = "pull.employees"
    case pullPunches = "pull.punches"
    case pullMessages = "pull.messages"
    case heartbeat

    var displayName: String {
        switch self {
        case .auth: "Sign-in"
        case .pushDeletions: "Upload deletions"
        case .pushEmployees: "Upload employees"
        case .pushPunches: "Upload punches"
        case .pushReceipts: "Upload read receipts"
        case .quarantineRetry: "Retry held rows"
        case .pullEmployees: "Download employees"
        case .pullPunches: "Download punches"
        case .pullMessages: "Download messages"
        case .heartbeat: "Status heartbeat"
        }
    }
}

nonisolated struct StageFailure: Codable, Sendable, Equatable {
    var stage: SyncStage
    var message: String
    var at: Date
}

nonisolated enum RunOutcome: String, Codable, Sendable {
    /// Every stage succeeded and nothing new was quarantined.
    case ok
    /// At least one stage failed (or rows were newly quarantined) but the
    /// rest of the run carried on.
    case partial
    /// Nothing useful happened — e.g. sign-in rejected.
    case failed
    /// No network. Its own state, not an error.
    case offline
}

/// A pushed row the server rejected on its own merits (non-auth 4xx),
/// isolated by bisecting its batch and set aside so it can't block the rest
/// of the queue. The local row keeps `needsSync == true`.
nonisolated struct QuarantinedRow: Codable, Sendable, Equatable, Identifiable {
    var table: String
    var rowID: UUID
    var label: String
    var status: Int
    var body: String
    var firstSeenAt: Date
    var lastAttemptAt: Date
    var attempts: Int

    var id: String { "\(table)/\(rowID.uuidString)" }
}

/// The pull refused a remote card number because a *different* local
/// employee already holds it (local `rfidTag` is unique). While this is
/// open, the kiosk pushes the server's tag for `employeeID` rather than its
/// own, so it can never overwrite the portal's real card number with a
/// local value or a `PENDING:` placeholder.
nonisolated struct RFIDConflict: Codable, Sendable, Equatable, Identifiable {
    var employeeID: UUID
    var employeeName: String
    var remoteTag: String
    /// The local tag at detection time. If an admin later changes the tag
    /// on the iPad, that deliberate edit wins and the conflict closes.
    var localTagAtDetection: String
    var holderID: UUID
    var holderName: String
    var detectedAt: Date
    var lastSeenAt: Date

    var id: UUID { employeeID }
}

nonisolated enum SkipReason: String, Codable, Sendable, CaseIterable {
    case missingEmployee
    case deferredTombstone
    case undecodable
    case missingFields

    var displayName: String {
        switch self {
        case .missingEmployee: "Punch for an employee not on this iPad yet"
        case .deferredTombstone: "Deletion waiting on unsynced local changes"
        case .undecodable: "Row could not be read"
        case .missingFields: "Row missing required fields"
        }
    }
}

/// A pulled row that could not be applied. It holds the table's watermark
/// back (so paging re-delivers it) until it has failed `SyncEngine.parkAfterRuns`
/// runs; after that it is "parked": the watermark may pass it, and it is
/// re-fetched by id on every run instead, so one permanently bad row can
/// neither be lost nor make every pull re-download everything behind it.
nonisolated struct SkippedRow: Codable, Sendable, Equatable, Identifiable {
    var table: String
    var rowID: UUID
    var reason: SkipReason
    var firstSeenAt: Date
    var lastSeenAt: Date
    var runs: Int

    var id: String { "\(table)/\(rowID.uuidString)" }
}

nonisolated struct PersistedSyncState: Codable, Sendable, Equatable {
    var watermarks: [String: PullWatermark] = [:]
    var migratedLegacyWatermark = false
    var quarantine: [QuarantinedRow] = []
    var conflicts: [RFIDConflict] = []
    var skipped: [SkippedRow] = []
    var lastAttemptAt: Date?
    var lastSuccessAt: Date?
    var lastOutcome: RunOutcome?
    var lastFailures: [StageFailure] = []
    var consecutiveFailures = 0
    var lastQuarantineRetryAt: Date?
    var offlineSince: Date?

    init() {}

    enum CodingKeys: String, CodingKey {
        case watermarks, migratedLegacyWatermark, quarantine, conflicts, skipped
        case lastAttemptAt, lastSuccessAt, lastOutcome, lastFailures
        case consecutiveFailures, lastQuarantineRetryAt, offlineSince
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        watermarks = (try? c.decodeIfPresent([String: PullWatermark].self, forKey: .watermarks)) ?? [:]
        migratedLegacyWatermark = (try? c.decodeIfPresent(Bool.self, forKey: .migratedLegacyWatermark)) ?? false
        quarantine = (try? c.decodeIfPresent([QuarantinedRow].self, forKey: .quarantine)) ?? []
        conflicts = (try? c.decodeIfPresent([RFIDConflict].self, forKey: .conflicts)) ?? []
        skipped = (try? c.decodeIfPresent([SkippedRow].self, forKey: .skipped)) ?? []
        lastAttemptAt = try? c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        lastSuccessAt = try? c.decodeIfPresent(Date.self, forKey: .lastSuccessAt)
        lastOutcome = try? c.decodeIfPresent(RunOutcome.self, forKey: .lastOutcome)
        lastFailures = (try? c.decodeIfPresent([StageFailure].self, forKey: .lastFailures)) ?? []
        consecutiveFailures = (try? c.decodeIfPresent(Int.self, forKey: .consecutiveFailures)) ?? 0
        lastQuarantineRetryAt = try? c.decodeIfPresent(Date.self, forKey: .lastQuarantineRetryAt)
        offlineSince = try? c.decodeIfPresent(Date.self, forKey: .offlineSince)
    }
}

// MARK: - Store

/// Owns `PersistedSyncState`. Observable so the admin screen tracks the
/// quarantine / conflict lists directly; every mutation is written through
/// to UserDefaults immediately (the blob is a few KB at most — lists are
/// capped).
@Observable
@MainActor
final class SyncStateStore {
    static let storageKey = "sync.state.v1"
    /// Caps so a pathological server can't grow the blob without bound.
    /// Evicting a quarantine entry is harmless (the row simply rejoins a
    /// normal batch and is re-isolated); evicting a conflict could let a
    /// push overwrite a card number, so that cap is far above any real
    /// roster. Skipped rows are never evicted here — `SyncEngine` refuses
    /// to *add* past `maxSkippedRows` instead (see `bookkeepPage`), so an
    /// entry can never be dropped before it reaches the park threshold.
    static let maxQuarantineEntries = 500
    static let maxConflictEntries = 2000
    static let maxSkippedRows = 20_000

    private(set) var state: PersistedSyncState
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(PersistedSyncState.self, from: data) {
            state = decoded
        } else {
            state = PersistedSyncState()
        }
        migrateLegacyWatermarkIfNeeded()
    }

    func update(_ body: (inout PersistedSyncState) -> Void) {
        var copy = state
        body(&copy)
        if copy.quarantine.count > Self.maxQuarantineEntries {
            copy.quarantine = Array(copy.quarantine.suffix(Self.maxQuarantineEntries))
        }
        if copy.conflicts.count > Self.maxConflictEntries {
            copy.conflicts = Array(copy.conflicts.suffix(Self.maxConflictEntries))
        }
        guard copy != state else { return }
        state = copy
        if let data = try? JSONEncoder().encode(copy) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    /// The old build kept one watermark for employees *and* punches and
    /// never paged, so on a table with more changed rows than PostgREST's
    /// ~1000-row cap it could advance past rows it never received (worst
    /// case: a bulk import sharing one `updated_at`). That value cannot be
    /// trusted as a per-table starting point, so the migration deliberately
    /// starts both tables from the beginning once. The re-download is
    /// non-destructive: unchanged rows are not rewritten and locally dirty
    /// rows win last-write-wins exactly as before.
    private func migrateLegacyWatermarkIfNeeded() {
        guard !state.migratedLegacyWatermark else { return }
        update { state in
            state.migratedLegacyWatermark = true
            state.watermarks = [:]
        }
    }
}
