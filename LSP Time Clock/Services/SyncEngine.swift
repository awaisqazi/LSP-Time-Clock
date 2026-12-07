import Foundation
import Observation
import SwiftData
import UIKit

// MARK: - Health summary

/// Compact, cheap-to-read sync health for an at-a-glance indicator (e.g. a
/// small dot on the Idle screen).
///
/// Read it as `syncEngine.health`. It is a stored value that is only
/// reassigned when something in it actually changes, so a view that reads
/// it re-renders on real transitions only — not on every sync or poll.
///
/// - `state`:
///   - `.notConfigured` — no kiosk password stored; sync is off.
///   - `.syncing` — a run is uploading queued work or doing the first
///     download. Routine "nothing to do" polls do *not* enter this state,
///     so an indicator doesn't flicker every few minutes.
///   - `.healthy` — last run reached the server and nothing needs a human.
///     There may still be a few rows queued (`pendingCount`).
///   - `.offline` — no network. Not an error: punches queue locally and go
///     up automatically when the network returns.
///   - `.needsAttention` — something will not fix itself: sign-in rejected,
///     repeated failures, rows held back by the server, card-number
///     conflicts, punches with no employee, or uploads stuck for hours.
/// - `pendingCount`: rows waiting to upload (excludes held/orphaned rows).
/// - `lastSuccessAt`: last fully successful run; persisted across launches.
/// - `message`: one short human sentence describing the state.
nonisolated struct SyncHealth: Equatable, Sendable {
    nonisolated enum State: String, Sendable {
        case notConfigured, syncing, healthy, offline, needsAttention
    }

    var state: State
    var pendingCount: Int
    var lastSuccessAt: Date?
    var message: String
}

/// Local rows waiting on the server, as of the last refresh.
nonisolated struct PendingSnapshot: Equatable, Sendable {
    var employees = 0
    var punches = 0
    var receipts = 0
    var deletions = 0
    /// Dirty punches whose employee no longer exists locally. They can
    /// never satisfy the server's FK, so they are reported here and kept
    /// out of `total` instead of inflating it forever.
    var orphanPunches = 0
    var quarantined = 0
    var oldestPendingAt: Date?
    /// Every local row not yet on the server — held, orphaned and waiting
    /// rows included. This is what the heartbeat's `pending_push` reports.
    var unsentTotal = 0

    /// Rows the next sync will try to upload (excludes held/orphaned rows).
    var total: Int { employees + punches + receipts + deletions }
}

/// What one sync run did. Kept for the admin screen and the self-test.
nonisolated struct RunReport: Sendable {
    var startedAt: Date
    var finishedAt: Date?
    var manual: Bool
    var failures: [StageFailure] = []
    var offline = false
    var authFailed = false
    var interrupted = false
    /// Sign-in could not complete for a non-credential reason (e.g. 5xx).
    var blocked = false
    var outcome: RunOutcome = .ok
    var pushed = 0
    var pulled = 0
    var modelWrites = 0
    var deferred = 0
    var unreadableRows = 0
    /// Pulled rows not applied because the local copy has unsent work.
    var keptLocal = 0
    /// Dirty punches held back because their employee isn't on the server yet.
    var waitingOnEmployee = 0
    /// Rows a push stage ran out of isolation budget for (retried next run).
    var unresolvedRows = 0
    var releasedEmployees = 0
    var newlyQuarantined = 0
    var released = 0
    var heartbeatSent = false

    /// Stops the remaining stages (no network / no valid session).
    var halted: Bool { offline || authFailed || interrupted || blocked }
}

/// Everything the engine talks to. `live()` is the production wiring; the
/// DEBUG self-test builds a sandboxed one with a fake transport.
struct SyncDependencies {
    var api: SupabaseAPI
    var credentials: CredentialStore
    var state: SyncStateStore
    var kioskID: String
    var settings: UserDefaults
    var monitorsConnectivity: Bool
    var usesBackgroundTasks: Bool
    /// Where today's shift-task plan is cached; nil keeps it in memory only.
    var shiftPlanURL: URL? = nil

    static func live() -> SyncDependencies {
        // Order matters: the kiosk id must be decided from the *pre-existing*
        // install state, before anything below could store a credential.
        let kioskID = SupabaseConfig.kioskID
        CredentialStore.live.migrateFromUserDefaults()
        return SyncDependencies(
            api: SupabaseAPI(),
            credentials: .live,
            state: SyncStateStore(),
            kioskID: kioskID,
            settings: .standard,
            monitorsConnectivity: true,
            usesBackgroundTasks: true,
            shiftPlanURL: ShiftPlanStore.liveURL
        )
    }
}

// MARK: - Engine

/// Opportunistic two-way replication between the kiosk's SwiftData store
/// and Supabase.
///
/// Design rule that everything else follows from: **the kiosk must work
/// perfectly with no network at all.** Sync is never on the critical path
/// of a punch. Each run is push (deletions → employees → punches →
/// receipts → held-row retry → shift sign-offs) then pull (employees,
/// punches, messages, shift plan) then a heartbeat, and each stage is isolated: one failing stage is recorded
/// and the rest still run, a single bad row is quarantined instead of
/// blocking its batch, and the heartbeat reports the truth either way.
@Observable
@MainActor
final class SyncEngine {

    // MARK: Health (bind indicators to this)

    private(set) var health = SyncHealth(state: .notConfigured, pendingCount: 0, lastSuccessAt: nil, message: "")

    // MARK: Admin-facing state

    private(set) var isSyncing = false
    private(set) var isSignedIn = false
    private(set) var isConfigured: Bool
    private(set) var isOnline = true
    private(set) var pending = PendingSnapshot()
    private(set) var lastRun: RunReport?
    /// Result of the last explicit "Save & Sign In" — separate from sync
    /// errors so a typo never paints the whole kiosk as broken.
    private(set) var signInError: String?
    private(set) var countsError: String?
    private(set) var authRetryAfter: Date?
    private(set) var authFailureCount = 0
    private(set) var deviceLabel: String
    let kioskID: String

    /// Last good coordinator shift-task plan (cached on disk). Only trust it
    /// through `ShiftTasks.isUsable`. Written by `SyncEngine+ShiftTasks`.
    var shiftPlan: ShiftPlan?
    /// True while `refreshShiftPlanIfStale` is fetching, so idle refreshes
    /// never overlap.
    @ObservationIgnored var isRefreshingShiftPlan = false
    /// Set when `studio_ops_kiosk_tick` answered "function not found":
    /// mid-shift saves are not tried again before this time, so a queued
    /// draft doesn't cost a 404 on every sync run. In memory only.
    @ObservationIgnored var shiftTickUnavailableUntil: Date?

    /// Persisted bookkeeping (watermarks, quarantine, conflicts, skipped rows,
    /// last success…). Observable through the store.
    var persisted: PersistedSyncState { store.state }

    var pendingEmployees: Int { pending.employees }
    var pendingPunches: Int { pending.punches }
    var pendingReceipts: Int { pending.receipts }
    var pendingDeletions: Int { pending.deletions }
    var pendingTotal: Int { pending.total }
    var lastSyncAt: Date? { store.state.lastSuccessAt }
    var lastAttemptAt: Date? { store.state.lastAttemptAt }
    /// First failure of the most recent run that had one (nil after a clean run).
    var lastError: String? { store.state.lastFailures.first?.message }
    var accountEmail: String { credentials.email }
    var lastPulledCount: Int { lastRun?.pulled ?? 0 }
    var lastPushedCount: Int { lastRun?.pushed ?? 0 }
    var isAuthCoolingDown: Bool {
        guard let authRetryAfter else { return false }
        return Date() < authRetryAfter
    }
    var passwordStorage: CredentialLocation { credentials.location(of: .password) }

    // MARK: Tunables

    /// Minimum spacing between the automatic triggers (returning to Idle).
    nonisolated static let debounceInterval: TimeInterval = 10
    /// Background cadence while the kiosk sits on the Idle screen.
    nonisolated static let idlePollInterval: TimeInterval = 180
    nonisolated static let sceneActiveDebounce: TimeInterval = 5
    /// Back-to-back runs allowed when requests keep arriving mid-run.
    static let maxChainedRuns = 3
    private static let authBackoffBase: TimeInterval = 60
    private static let authBackoffCap: TimeInterval = 1800
    /// Uploads older than this flip health to "needs attention".
    static let stalePendingThreshold: TimeInterval = 6 * 3600

    // MARK: Internals

    @ObservationIgnored let context: ModelContext
    @ObservationIgnored let api: SupabaseAPI
    @ObservationIgnored let credentials: CredentialStore
    @ObservationIgnored let store: SyncStateStore
    @ObservationIgnored let shiftPlanStore: ShiftPlanStore
    @ObservationIgnored private let settings: UserDefaults
    @ObservationIgnored private let usesBackgroundTasks: Bool
    @ObservationIgnored private var connectivity: ConnectivityMonitor?

    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var rerunRequested = false
    @ObservationIgnored private var rerunManual = false
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var lastTriggerAt: Date?
    @ObservationIgnored private var lastOfflineProbeAt: Date?

    /// Per-run scratch, reset at the start of each run.
    @ObservationIgnored var report = RunReport(startedAt: .distantPast, manual: false)
    /// Quarantine entries created during the current run (not retried in it).
    @ObservationIgnored var quarantinedThisRun: Set<String> = []
    /// Skipped-row entries already counted during the current run.
    @ObservationIgnored var skippedSeenThisRun: Set<String> = []

    convenience init(container: ModelContainer) {
        self.init(container: container, dependencies: .live())
    }

    init(container: ModelContainer, dependencies: SyncDependencies) {
        // The main context is deliberate: views observe it through @Query,
        // so a pull lands on screen without any extra plumbing. Merges
        // yield every few dozen rows to keep the UI responsive.
        context = container.mainContext
        api = dependencies.api
        credentials = dependencies.credentials
        store = dependencies.state
        shiftPlanStore = ShiftPlanStore(url: dependencies.shiftPlanURL)
        shiftPlan = shiftPlanStore.plan
        settings = dependencies.settings
        usesBackgroundTasks = dependencies.usesBackgroundTasks
        kioskID = dependencies.kioskID
        isConfigured = dependencies.credentials.isConfigured
        deviceLabel = dependencies.settings.string(forKey: KioskIdentity.labelKey) ?? ""

        if dependencies.monitorsConnectivity {
            let monitor = ConnectivityMonitor()
            monitor.onChange = { [weak self] online in self?.connectivityChanged(online) }
            monitor.start()
            connectivity = monitor
        }
        // Launch safety net for the derived clocked-in flag (cheap; see
        // `reconcileClockedInFlags`).
        do {
            try reconcileClockedInFlags()
        } catch {
            countsError = "Could not check clocked-in status: \(describe(error))"
        }
        refreshPendingCounts()
    }

    // MARK: - Triggers

    /// Debounced trigger (returning to Idle, idle poll). A request that
    /// arrives while a run is in flight is never dropped — it schedules one
    /// follow-up run.
    func requestSync(minInterval: TimeInterval = SyncEngine.debounceInterval) {
        trigger(minInterval: minInterval, manual: false)
    }

    /// Immediate trigger right after a punch is committed.
    func syncAfterPunch() {
        trigger(minInterval: 0, manual: false)
    }

    /// Scene became active (iPad woke, app returned to the foreground).
    func sceneDidBecomeActive() {
        trigger(minInterval: Self.sceneActiveDebounce, manual: false)
    }

    /// Manual run from the admin screen: bypasses debounce, auth back-off
    /// and the offline short-circuit, and retries held (quarantined) rows
    /// immediately. Returns when the run (and any chained run) finishes.
    func syncNow() async {
        trigger(minInterval: 0, manual: true)
        await runTask?.value
    }

    /// Starts the slow background poll while the Idle screen is visible.
    /// The poll only *requests* runs; the engine owns the run task, so
    /// leaving Idle (which cancels the poll) can never cancel an upload.
    func startIdlePolling() {
        guard idleTask == nil else { return }
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(SyncEngine.idlePollInterval))
                if Task.isCancelled { return }
                self?.trigger(minInterval: SyncEngine.idlePollInterval / 2, manual: false, probeIfOffline: true)
            }
        }
    }

    func stopIdlePolling() {
        idleTask?.cancel()
        idleTask = nil
    }

    /// How often the idle poll still tries while NWPathMonitor reports
    /// offline, in case the monitor is wrong (captive Wi-Fi, stale path).
    static let offlineProbeInterval: TimeInterval = 600

    private func trigger(minInterval: TimeInterval, manual: Bool, probeIfOffline: Bool = false) {
        // Re-read every time: credentials can change (sign-in, reinstall)
        // after the engine was created.
        let configured = credentials.isConfigured
        if configured != isConfigured { isConfigured = configured }
        guard isConfigured else {
            refreshPendingCounts()
            return
        }
        if !manual {
            guard !isAuthCoolingDown else { return }
            if !isOnline {
                let probeDue = probeIfOffline
                    && Date().timeIntervalSince(lastOfflineProbeAt ?? .distantPast) >= Self.offlineProbeInterval
                guard probeDue else {
                    updateHealth()
                    return
                }
                lastOfflineProbeAt = Date()
            }
        }
        if runTask != nil {
            // A debounced request that lands within its debounce window of
            // the run already in flight is covered by that run (e.g. launch
            // + scene-active). Anything else — a punch, a manual tap, a
            // request after the window — schedules exactly one follow-up.
            if !manual, minInterval > 0, let lastTriggerAt,
               Date().timeIntervalSince(lastTriggerAt) < minInterval {
                return
            }
            rerunRequested = true
            rerunManual = rerunManual || manual
            return
        }
        if !manual, let lastTriggerAt, Date().timeIntervalSince(lastTriggerAt) < minInterval { return }
        startRunLoop(manual: manual)
    }

    private func startRunLoop(manual: Bool) {
        lastTriggerAt = Date()
        beginBackgroundTask()
        runTask = Task { [weak self] in
            await self?.runLoop(manual: manual)
        }
    }

    private func runLoop(manual: Bool) async {
        var manual = manual
        var passes = 0
        repeat {
            rerunRequested = false
            await performRun(manual: manual)
            manual = rerunManual
            rerunManual = false
            passes += 1
        } while rerunRequested && passes < Self.maxChainedRuns && !Task.isCancelled
            && lastRun?.outcome != .offline && !(lastRun?.authFailed ?? false)
        rerunRequested = false
        runTask = nil
        endBackgroundTask()
    }

    private func connectivityChanged(_ online: Bool) {
        isOnline = online
        updateHealth()
        guard online else { return }
        // Give DHCP/DNS a moment after the path flips to satisfied.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.trigger(minInterval: 0, manual: false)
        }
    }

    // MARK: - Background execution

    /// Wraps each run so a punch upload can finish if the iPad locks or the
    /// app is backgrounded mid-request.
    private func beginBackgroundTask() {
        guard usesBackgroundTasks, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "LSP cloud sync") { [weak self] in
            MainActor.assumeIsolated {
                // Out of background time: stop cleanly. Dirty flags are only
                // cleared after a confirmed upload, so nothing is lost.
                self?.runTask?.cancel()
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Credentials & settings

    /// Verifies the typed credentials and, only if they work, persists them.
    /// A typo never touches the working session, the stored password, or
    /// the auth back-off; it only sets `signInError`.
    func signIn(email: String, password: String) async {
        let trimmed = email.trimmingCharacters(in: .whitespaces)
        signInError = nil
        do {
            try await api.signIn(email: trimmed, password: password)
            isConfigured = credentials.isConfigured
            isSignedIn = true
            clearAuthBackoff()
            updateHealth()
            await syncNow()
        } catch {
            signInError = describe(error)
            updateHealth()
        }
    }

    func setDeviceLabel(_ label: String) {
        let trimmed = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard trimmed != deviceLabel else { return }
        deviceLabel = trimmed
        settings.set(trimmed, forKey: KioskIdentity.labelKey)
        requestSync(minInterval: 0)
    }

    /// "Re-download everything": forgets the pull watermarks (and skipped-row
    /// bookkeeping) so the next run re-reads every table from the start.
    /// Non-destructive: locally dirty rows win last-write-wins exactly as on
    /// a normal pull, unchanged rows are not rewritten, and nothing local is
    /// deleted except rows the server has tombstoned.
    func resetPullWatermarks() async {
        store.update { state in
            state.watermarks = [:]
            state.skipped = []
        }
        await syncNow()
    }

    // MARK: - Auth back-off

    private func noteAuthFailure() {
        authFailureCount += 1
        let delay = min(
            Self.authBackoffCap,
            Self.authBackoffBase * pow(2, Double(authFailureCount - 1))
        )
        authRetryAfter = Date().addingTimeInterval(delay)
    }

    private func clearAuthBackoff() {
        authFailureCount = 0
        authRetryAfter = nil
    }

    // MARK: - The sync run

    private func performRun(manual: Bool) async {
        report = RunReport(startedAt: Date(), manual: manual)
        quarantinedThisRun = []
        skippedSeenThisRun = []
        let baselineFailures = store.state.consecutiveFailures
        isSyncing = true
        store.update { $0.lastAttemptAt = self.report.startedAt }
        updateHealth()

        let authenticated = await stage(.auth) {
            try await self.api.ensureSignedIn()
            self.isSignedIn = true
            self.clearAuthBackoff()
        }
        if !authenticated && !report.halted { report.blocked = true }

        // Push. Employees before punches because of the punches' FK; if the
        // employee upload fails outright, punches/receipts wait a run rather
        // than being quarantined for an FK the next run will satisfy.
        await stage(.pushDeletions) { try await self.pushDeletions() }
        let employeesOK = await stage(.pushEmployees) { try await self.pushEmployees() }
        if employeesOK {
            await stage(.pushPunches) { try await self.pushPunches() }
            await stage(.pushReceipts) { try await self.pushReceipts() }
            if shouldRetryQuarantine(manual: manual) {
                await stage(.quarantineRetry) { try await self.retryQuarantine() }
                // A held employee just reached the server: its punches and
                // receipts (skipped above) can go up in this same run.
                if report.releasedEmployees > 0 {
                    await stage(.pushPunches) { try await self.pushPunches() }
                    await stage(.pushReceipts) { try await self.pushReceipts() }
                }
            }
            // After punches: the server needs the punch row. Quiet by
            // design (see SyncEngine+ShiftTasks), so it is not a `stage`.
            if !report.halted { await pushShiftSignoffs() }
        } else if !report.halted {
            report.failures.append(StageFailure(
                stage: .pushPunches,
                message: "Skipped this run because the employee upload failed.",
                at: Date()
            ))
        }

        // Pull. Runs even when a push stage failed.
        await stage(.pullEmployees) { try await self.pullEmployees() }
        await stage(.pullPunches) { try await self.pullPunches() }
        await stage(.pullMessages) { try await self.pullMessages() }
        if !report.halted { await pullShiftPlan() }

        // Whatever stopped the run (offline mid-pull, a failed stage, an
        // interruption), the derived clocked-in flag must match the punches
        // that were actually saved. Purely local, so it runs even halted.
        do {
            try reconcileClockedInFlags()
        } catch {
            report.failures.append(StageFailure(
                stage: .pullPunches,
                message: "Could not update clocked-in status: \(describe(error))",
                at: Date()
            ))
        }

        // The run reached the server, so the network works whatever
        // NWPathMonitor last said (an offline probe that succeeded).
        if !report.offline && !isOnline && report.failures.allSatisfy({ $0.stage != .auth }) && !report.blocked {
            isOnline = true
        }

        refreshPendingCounts()
        finalize(baselineFailures: baselineFailures)

        // Heartbeat — also after failed/partial runs, carrying the real
        // error. Impossible only without network or a session.
        if !report.halted {
            let sent = await stage(.heartbeat) { try await self.sendHeartbeat() }
            report.heartbeatSent = sent
            if !sent { finalize(baselineFailures: baselineFailures) }
        }

        report.finishedAt = Date()
        lastRun = report
        isSyncing = false
        refreshPendingCounts()
    }

    /// Runs one stage, turning its error into a recorded failure. Returns
    /// whether it succeeded. Skipped (returns false) once the run is halted.
    @discardableResult
    private func stage(_ stage: SyncStage, _ body: () async throws -> Void) async -> Bool {
        guard !report.halted else { return false }
        do {
            try await body()
            return true
        } catch {
            record(error, stage: stage)
            return false
        }
    }

    private func record(_ error: any Error, stage: SyncStage) {
        let supabase = error as? SupabaseError
        if Task.isCancelled {
            report.interrupted = true
            report.failures.append(StageFailure(stage: stage, message: "Interrupted before finishing (app suspended).", at: Date()))
            return
        }
        if supabase?.isTransport == true {
            report.offline = true
            return
        }
        switch supabase {
        case .unauthorized?:
            noteAuthFailure()
            isSignedIn = false
            report.authFailed = true
        case .notConfigured?:
            isSignedIn = false
            report.authFailed = true
        default:
            break
        }
        report.failures.append(StageFailure(stage: stage, message: describe(error), at: Date()))
    }

    /// Computes the outcome and writes it to the persisted state. Called
    /// before the heartbeat (so the heartbeat reports this run) and again
    /// if the heartbeat itself fails. Idempotent per run.
    private func finalize(baselineFailures: Int) {
        let failures = report.failures
        let dataStagesOK = failures.allSatisfy { $0.stage == .heartbeat }
        let outcome: RunOutcome
        if report.offline {
            outcome = .offline
        } else if report.authFailed || report.blocked {
            outcome = .failed
        } else if !failures.isEmpty || report.newlyQuarantined > 0 {
            outcome = .partial
        } else {
            outcome = .ok
        }
        report.outcome = outcome
        let now = Date()
        store.update { state in
            state.lastOutcome = outcome
            switch outcome {
            case .offline:
                if state.offlineSince == nil { state.offlineSince = now }
                state.consecutiveFailures = baselineFailures
            case .ok, .partial, .failed:
                state.offlineSince = nil
                if failures.isEmpty {
                    state.lastFailures = []
                    state.consecutiveFailures = 0
                } else {
                    state.lastFailures = failures
                    state.consecutiveFailures = baselineFailures + 1
                }
                if outcome != .failed && dataStagesOK { state.lastSuccessAt = now }
            }
        }
    }

    // MARK: - Heartbeat

    private func sendHeartbeat() async throws {
        let state = store.state
        let failures = report.failures.filter { $0.stage != .heartbeat }
        let heldMessage: String? = state.quarantine.isEmpty
            ? nil
            : "\(state.quarantine.count) row(s) held back by the server"
        let failingStage = failures.first?.stage.rawValue
            ?? state.quarantine.first.map { Self.pushStage(forTable: $0.table).rawValue }
        let oldestAge = pending.oldestPendingAt.map { max(0, Int(Date().timeIntervalSince($0))) }

        let status = KioskStatusPush(
            id: kioskID,
            lastSeenAt: Date(),
            appVersion: SupabaseConfig.appVersion,
            // Everything not yet uploaded, held/orphaned/waiting rows
            // included, so the portal never shows 0 while punches are stuck.
            // The sendable vs held breakdown is in `detail`.
            pendingPush: pending.unsentTotal,
            detail: KioskStatusPush.Detail(
                employees: pending.employees,
                punches: pending.punches,
                receipts: pending.receipts,
                deletions: pending.deletions,
                lastError: failures.first?.message ?? heldMessage,
                runOutcome: report.outcome.rawValue,
                failingStage: failingStage,
                lastErrorAt: failures.first?.at,
                consecutiveFailures: state.consecutiveFailures,
                lastSuccessAt: state.lastSuccessAt,
                oldestPendingAt: pending.oldestPendingAt,
                oldestPendingAgeSeconds: oldestAge,
                orphanPunches: pending.orphanPunches,
                quarantined: state.quarantine.count,
                rfidConflicts: state.conflicts.count,
                skippedRows: state.skipped.count,
                deviceLabel: deviceLabel,
                deviceModel: SupabaseConfig.deviceModel,
                osVersion: SupabaseConfig.osVersion,
                credentialStorage: credentials.location(of: .password).rawValue
            )
        )
        try await api.upsert(table: SupabaseTable.kioskStatus, rows: [status], onConflict: "id")
    }

    static func pushStage(forTable table: String) -> SyncStage {
        switch table {
        case SupabaseTable.employees: .pushEmployees
        case SupabaseTable.receipts: .pushReceipts
        case SupabaseTable.deletions: .pushDeletions
        default: .pushPunches
        }
    }

    // MARK: - Pending counts & health

    func refreshPendingCounts() {
        do {
            let dirtyEmployees = try context.fetchCount(
                FetchDescriptor<Employee>(predicate: #Predicate { $0.needsSync == true }))
            let dirtyPunches = try context.fetchCount(
                FetchDescriptor<PunchLog>(predicate: #Predicate { $0.needsSync == true && $0.employee != nil }))
            let orphans = try context.fetchCount(
                FetchDescriptor<PunchLog>(predicate: #Predicate { $0.needsSync == true && $0.employee == nil }))
            let dirtyReceipts = try context.fetchCount(
                FetchDescriptor<MessageReceipt>(predicate: #Predicate { $0.needsSync == true }))
            let deletions = try context.fetchCount(FetchDescriptor<PendingDeletion>())

            let held = store.state.quarantine
            func heldCount(_ table: String) -> Int { held.filter { $0.table == table }.count }

            var snapshot = PendingSnapshot()
            snapshot.employees = max(0, dirtyEmployees - heldCount(SupabaseTable.employees))
            snapshot.punches = max(0, dirtyPunches - heldCount(SupabaseTable.punches))
            snapshot.receipts = max(0, dirtyReceipts - heldCount(SupabaseTable.receipts))
            snapshot.deletions = max(0, deletions - heldCount(SupabaseTable.deletions))
            snapshot.orphanPunches = orphans
            snapshot.unsentTotal = dirtyEmployees + dirtyPunches + orphans + dirtyReceipts + deletions
            snapshot.quarantined = held.count
            snapshot.oldestPendingAt = try oldestPendingDate()
            if snapshot != pending { pending = snapshot }
            countsError = nil
        } catch {
            // Surfaced, not swallowed: a store that can't be counted is a
            // store the push can't read either.
            countsError = "Could not read the local queue: \(describe(error))"
        }
        updateHealth()
    }

    private func oldestPendingDate() throws -> Date? {
        var punch = FetchDescriptor<PunchLog>(
            predicate: #Predicate { $0.needsSync == true && $0.employee != nil },
            sortBy: [SortDescriptor(\.updatedAt)]
        )
        punch.fetchLimit = 1
        var employee = FetchDescriptor<Employee>(
            predicate: #Predicate { $0.needsSync == true },
            sortBy: [SortDescriptor(\.updatedAt)]
        )
        employee.fetchLimit = 1
        var deletion = FetchDescriptor<PendingDeletion>(sortBy: [SortDescriptor(\.queuedAt)])
        deletion.fetchLimit = 1
        var receipt = FetchDescriptor<MessageReceipt>(
            predicate: #Predicate { $0.needsSync == true },
            sortBy: [SortDescriptor(\.seenAt)]
        )
        receipt.fetchLimit = 1

        let candidates: [Date?] = [
            try context.fetch(punch).first?.updatedAt,
            try context.fetch(employee).first?.updatedAt,
            try context.fetch(deletion).first?.queuedAt,
            try context.fetch(receipt).first?.seenAt,
        ]
        return candidates.compactMap { $0 }.min()
    }

    func updateHealth() {
        let state = store.state
        let total = pending.total
        let next: SyncHealth
        if !isConfigured {
            next = SyncHealth(state: .notConfigured, pendingCount: total, lastSuccessAt: state.lastSuccessAt,
                              message: "Cloud sync is not set up on this iPad.")
        } else if isSyncing && (total > 0 || state.lastSuccessAt == nil) {
            next = SyncHealth(state: .syncing, pendingCount: total, lastSuccessAt: state.lastSuccessAt,
                              message: state.lastSuccessAt == nil
                                ? "Downloading studio data…"
                                : "Uploading \(total) change\(total == 1 ? "" : "s")…")
        } else if !isOnline || state.lastOutcome == .offline {
            next = SyncHealth(state: .offline, pendingCount: total, lastSuccessAt: state.lastSuccessAt,
                              message: total > 0
                                ? "Offline — \(total) change\(total == 1 ? "" : "s") saved on this iPad."
                                : "Offline — punches are saved on this iPad.")
        } else if let reason = attentionReason(state) {
            next = SyncHealth(state: .needsAttention, pendingCount: total, lastSuccessAt: state.lastSuccessAt,
                              message: reason)
        } else {
            next = SyncHealth(state: .healthy, pendingCount: total, lastSuccessAt: state.lastSuccessAt,
                              message: total > 0
                                ? "\(total) change\(total == 1 ? "" : "s") waiting to upload."
                                : "Up to date.")
        }
        if next != health { health = next }
    }

    private func attentionReason(_ state: PersistedSyncState) -> String? {
        if authFailureCount > 0 { return "Sign-in rejected — re-enter the kiosk password." }
        if let countsError { return countsError }
        // Never "healthy" without a success on record: a fresh iPad whose
        // first sync failed (or hasn't run yet) must say so.
        if state.lastSuccessAt == nil {
            if let failure = state.lastFailures.first {
                return "Has never synced successfully — \(failure.stage.displayName) failed."
            }
            return state.lastOutcome == nil
                ? "Waiting for the first sync."
                : "Has never synced successfully."
        }
        if state.consecutiveFailures >= 2 { return "The last \(state.consecutiveFailures) syncs had errors." }
        if state.lastOutcome == .failed || (state.lastOutcome == .partial && !state.lastFailures.isEmpty) {
            let stage = state.lastFailures.first?.stage.displayName ?? "A step"
            return "Last sync had a problem: \(stage) failed."
        }
        if !state.quarantine.isEmpty {
            return "\(state.quarantine.count) row\(state.quarantine.count == 1 ? "" : "s") held back by the server."
        }
        if !state.conflicts.isEmpty {
            return "\(state.conflicts.count) card-number conflict\(state.conflicts.count == 1 ? "" : "s")."
        }
        if pending.orphanPunches > 0 {
            return "\(pending.orphanPunches) punch\(pending.orphanPunches == 1 ? "" : "es") with no employee."
        }
        if let oldest = pending.oldestPendingAt,
           Date().timeIntervalSince(oldest) > Self.stalePendingThreshold,
           state.lastOutcome != .ok {
            return "Some changes have been waiting over 6 hours to upload."
        }
        return nil
    }

    // MARK: - Helpers

    func describe(_ error: any Error) -> String {
        if let supabase = error as? SupabaseError { return supabase.message }
        return error.localizedDescription
    }

    /// Saves only when the merge actually changed something.
    func saveIfNeeded() throws {
        if context.hasChanges { try context.save() }
    }

    func chunk<T>(_ items: [T], size: Int) -> [[T]] {
        guard items.count > size else { return items.isEmpty ? [] : [items] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
    }
}
