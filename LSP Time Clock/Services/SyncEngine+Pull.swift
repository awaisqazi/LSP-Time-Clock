import Foundation
import SwiftData

// MARK: - Pull
//
// Paging contract
// ---------------
// Every table is read in pages of `pageSize` rows (well under PostgREST's
// ~1000-row response cap) in a deterministic keyset order
// `(updated_at, id)`, looping until a short page. The in-run cursor is the
// last row's *verbatim* server `updated_at` string plus its id, so rows
// sharing one timestamp (a bulk import) page correctly and a microsecond
// value can never be truncated into a cursor that re-matches itself. The
// cursor must strictly advance on every page or the stage fails.
//
// Each table has its own persisted watermark, advanced after every saved
// page — but only across rows that were applied, and never past a row that
// was deferred (punch whose employee isn't here yet, tombstone waiting on
// unsynced local edits, row that failed to decode). Deferred rows are
// re-delivered by the next pull and counted; after `parkAfterRuns` runs a
// row is "parked" and re-fetched by id instead (oldest-retried first, in
// rotation), so one permanently bad row can't pin the watermark forever.
//
// Local work always wins over the pull: a row that is still dirty on this
// iPad (its upload failed, was skipped, or is held) or that has a pending
// local deletion is *kept local* — not overwritten, dirty flag untouched.
// That is safe without holding the watermark: when the local row finally
// uploads, the server re-stamps it and it comes back on a later pull.
//
// Overlap: until a watermark is "settled", the next pull starts
// `SupabaseConfig.pullOverlap` before it to catch rows that were stamped
// earlier but committed after we read past them. A watermark settles once
// a read has *started* at least that long (plus margin, server clock) after
// its timestamp — every transaction stamped at or before it had committed
// by then, so that read saw them all — and later pulls then start strictly
// after it. Within a run the cursor only moves forward, so overlap cannot
// loop, and an idle kiosk re-reads a bulk import's overlap window at most
// once more before settling.

extension SyncEngine {

    static let pageSize = 500
    static let maxPagesPerTable = 2000
    static let parkAfterRuns = 5
    static let parkedRetryLimit = 100
    /// Extra slack on top of `pullOverlap` before a watermark counts as settled.
    static let settleMargin: TimeInterval = 5
    static let mergeYieldStride = 50

    enum RowOutcome {
        case applied
        /// Local copy deliberately kept (dirty / pending deletion). Does not
        /// hold the watermark; see the file header.
        case keptLocal
        case deferred(SkipReason)
    }

    struct EmployeeIndex {
        var byID: [UUID: Employee] = [:]
        var byTag: [String: Employee] = [:]

        mutating func insert(_ employee: Employee) {
            byID[employee.id] = employee
            byTag[employee.rfidTag] = employee
        }

        mutating func remove(_ employee: Employee) {
            byID.removeValue(forKey: employee.id)
            if byTag[employee.rfidTag]?.id == employee.id {
                byTag.removeValue(forKey: employee.rfidTag)
            }
        }
    }

    func makeEmployeeIndex() throws -> EmployeeIndex {
        var index = EmployeeIndex()
        for employee in try context.fetch(FetchDescriptor<Employee>()) where !employee.isDeleted {
            if index.byID[employee.id] == nil { index.insert(employee) }
        }
        return index
    }

    /// Ids with a tombstone queued on this iPad but not yet pushed. A pull
    /// (in particular a full re-download) must never resurrect them.
    func pendingDeletionIDs() throws -> Set<UUID> {
        Set(try context.fetch(FetchDescriptor<PendingDeletion>()).map(\.entityID))
    }

    // MARK: Generic keyset pager

    /// `merge` is called once per page with a freshly-built view of local
    /// state (it must not cache indexes across pages: an admin can edit the
    /// roster while a long pull is yielding). `afterSave` runs after each
    /// page is saved.
    func pullTable<T: Decodable & Sendable>(
        _ table: String,
        as type: T.Type,
        merge: ([PageRow<T>]) async throws -> [RowOutcome],
        afterSave: () throws -> Void = {}
    ) async throws {
        try await retryParkedRows(table, as: type, merge: merge, afterSave: afterSave)

        var watermark = store.state.watermarks[table]
        var initialFilter: [URLQueryItem] = []
        if let watermark {
            if watermark.settled == true {
                initialFilter = [Self.keysetFilter(afterRaw: watermark.raw, id: watermark.id)]
            } else {
                let since = watermark.date.addingTimeInterval(-SupabaseConfig.pullOverlap)
                initialFilter = [URLQueryItem(name: "updated_at", value: "gte.\(SupabaseDate.string(from: since))")]
            }
        }

        var cursor: RowKey?
        var limit = Self.pageSize
        var shortPageCount: Int?
        var frozen = false
        var pages = 0
        var readStartedAt: Date?

        while true {
            pages += 1
            guard pages <= Self.maxPagesPerTable else {
                throw SupabaseError.decoding("\(table): paging did not finish after \(Self.maxPagesPerTable) pages")
            }
            var query = [
                URLQueryItem(name: "select", value: "*"),
                URLQueryItem(name: "order", value: "updated_at.asc,id.asc"),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
            if let cursor {
                query.append(Self.keysetFilter(afterRaw: cursor.updatedAtRaw, id: cursor.id))
            } else {
                query += initialFilter
            }

            let rows = try await api.fetchPage(T.self, table: table, query: query)
            if readStartedAt == nil { readStartedAt = await api.lastServerDate ?? Date() }
            if rows.isEmpty { break }
            if let shortPageCount {
                // A "short" page was followed by more rows: the server caps
                // responses below our page size. Page at its cap from here on
                // so a short page means "done" again.
                limit = max(1, min(limit, shortPageCount))
            }
            shortPageCount = nil

            guard let last = rows.last(where: { $0.key != nil })?.key else {
                throw SupabaseError.decoding("\(table): a page came back without readable row ids")
            }
            if let cursor {
                let previous = PullWatermark(raw: cursor.updatedAtRaw, id: cursor.id)
                guard PullWatermark(raw: last.updatedAtRaw, id: last.id).isAfter(previous) else {
                    // The server ignored the keyset filter or ordering. Fail
                    // loudly instead of re-reading the same page 2000 times.
                    throw SupabaseError.decoding("\(table): paging cursor did not advance (server returned rows at or before \(cursor.updatedAtRaw))")
                }
            }

            report.pulled += rows.count
            let outcomes = try await merge(rows)
            try saveIfNeeded()
            try afterSave()

            if let candidate = bookkeepPage(table, rows: rows, outcomes: outcomes, frozen: &frozen),
               candidate.isAfter(watermark) {
                watermark = candidate
                store.update { $0.watermarks[table] = candidate }
            }

            cursor = last
            if rows.count >= limit { continue }
            // Probably the end. Confirm with one more (normally empty) request
            // so a server-side cap below `limit` can't silently truncate.
            shortPageCount = rows.count
        }

        // Settle the watermark if this read began comfortably after it.
        if var final = watermark, final.settled != true, let readStartedAt,
           readStartedAt.timeIntervalSince(final.date) >= SupabaseConfig.pullOverlap + Self.settleMargin {
            final.settled = true
            store.update { $0.watermarks[table] = final }
        }
    }

    /// Re-fetches parked rows by id (they no longer hold the watermark).
    /// Least-recently-tried first, so with more than `parkedRetryLimit`
    /// parked rows every one of them still gets retried in rotation.
    private func retryParkedRows<T: Decodable & Sendable>(
        _ table: String,
        as type: T.Type,
        merge: ([PageRow<T>]) async throws -> [RowOutcome],
        afterSave: () throws -> Void
    ) async throws {
        let parked = store.state.skipped
            .filter { $0.table == table && $0.runs >= Self.parkAfterRuns && !skippedSeenThisRun.contains($0.id) }
            .sorted { $0.lastSeenAt < $1.lastSeenAt }
            .prefix(Self.parkedRetryLimit)
        guard !parked.isEmpty else { return }

        let list = parked.map { $0.rowID.uuidString.lowercased() }.joined(separator: ",")
        let rows = try await api.fetchPage(T.self, table: table, query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "in.(\(list))"),
        ])
        let outcomes = try await merge(rows)
        try saveIfNeeded()
        try afterSave()

        var ignoredFreeze = false
        _ = bookkeepPage(table, rows: rows, outcomes: outcomes, frozen: &ignoredFreeze)
        // Gone from the server entirely (hard-deleted): nothing left to retry.
        let returned = Set(rows.compactMap { $0.key?.id })
        let vanished = Set(parked.map(\.rowID)).subtracting(returned)
        if !vanished.isEmpty {
            store.update { state in
                state.skipped.removeAll { $0.table == table && vanished.contains($0.rowID) }
            }
        }
    }

    /// Skipped-row bookkeeping for one page in a single state write.
    /// Returns the watermark candidate: the last row of the contiguous
    /// prefix (across pages, via `frozen`) not held by a blocking deferral.
    private func bookkeepPage<T>(
        _ table: String,
        rows: [PageRow<T>],
        outcomes: [RowOutcome],
        frozen: inout Bool
    ) -> PullWatermark? {
        var candidate: PullWatermark?
        var stillFrozen = frozen
        let now = Date()
        store.update { state in
            var position: [String: Int] = [:]
            for (i, entry) in state.skipped.enumerated() { position[entry.id] = i }
            var resolved: Set<String> = []

            for (row, outcome) in zip(rows, outcomes) {
                guard let key = row.key else {
                    // No readable id/updated_at (both NOT NULL server-side):
                    // a malformed response. Can't defer what we can't name;
                    // counted and surfaced instead of pinning the watermark.
                    report.unreadableRows += 1
                    continue
                }
                let entryID = "\(table)/\(key.id.uuidString)"
                switch outcome {
                case .applied, .keptLocal:
                    if position[entryID] != nil { resolved.insert(entryID) }
                    if !stillFrozen { candidate = PullWatermark(raw: key.updatedAtRaw, id: key.id) }
                case .deferred(let reason):
                    report.deferred += 1
                    let firstTimeThisRun = skippedSeenThisRun.insert(entryID).inserted
                    var runs = 1
                    if let i = position[entryID] {
                        if firstTimeThisRun { state.skipped[i].runs += 1 }
                        state.skipped[i].lastSeenAt = now
                        state.skipped[i].reason = reason
                        runs = state.skipped[i].runs
                    } else if state.skipped.count < SyncStateStore.maxSkippedRows {
                        state.skipped.append(SkippedRow(
                            table: table, rowID: key.id, reason: reason,
                            firstSeenAt: now, lastSeenAt: now, runs: 1
                        ))
                        position[entryID] = state.skipped.count - 1
                    }
                    // Past the (practically unreachable) cap the row simply
                    // keeps blocking: the safe direction — nothing is lost.
                    if runs < Self.parkAfterRuns { stillFrozen = true }
                }
            }
            if !resolved.isEmpty { state.skipped.removeAll { resolved.contains($0.id) } }
        }
        frozen = stillFrozen
        return candidate
    }

    /// `(updated_at, id) > (raw, id)` as a PostgREST logic tree. The
    /// timestamp is quoted because it contains `.` and `:`.
    static func keysetFilter(afterRaw raw: String, id: UUID) -> URLQueryItem {
        let uuid = id.uuidString.lowercased()
        return URLQueryItem(
            name: "or",
            value: "(updated_at.gt.\"\(raw)\",and(updated_at.eq.\"\(raw)\",id.gt.\(uuid)))"
        )
    }

    // MARK: Employees

    func pullEmployees() async throws {
        try await pullTable(SupabaseTable.employees, as: RemoteEmployee.self, merge: { rows in
            // Rebuilt per page (~75 rows): admin edits made while an earlier
            // page was yielding are always seen.
            var index = try self.makeEmployeeIndex()
            let pendingDeletes = try self.pendingDeletionIDs()
            return await self.mergeEmployees(rows, index: &index, pendingDeletes: pendingDeletes)
        })
        try reconcileConflicts()
    }

    private func mergeEmployees(
        _ rows: [PageRow<RemoteEmployee>],
        index: inout EmployeeIndex,
        pendingDeletes: Set<UUID>
    ) async -> [RowOutcome] {
        var outcomes: [RowOutcome] = []
        outcomes.reserveCapacity(rows.count)
        for (n, row) in rows.enumerated() {
            if n > 0, n % Self.mergeYieldStride == 0 { await Task.yield() }
            guard let remote = row.value else {
                outcomes.append(.deferred(.undecodable))
                continue
            }
            outcomes.append(mergeEmployee(remote, index: &index, pendingDeletes: pendingDeletes))
        }
        return outcomes
    }

    /// Another employee currently holding `tag`, or nil if it is free for
    /// `employeeID`. Checked against the page index *and* the live context,
    /// since an admin may have assigned the card while this page yielded.
    private func holderOfTag(_ tag: String, otherThan employeeID: UUID?, index: EmployeeIndex) -> Employee? {
        if let holder = index.byTag[tag], holder.id != employeeID, !holder.isDeleted, holder.rfidTag == tag {
            return holder
        }
        if let holder = EmployeeLookup.byRFID(tag, in: context), holder.id != employeeID,
           !holder.isDeleted, holder.rfidTag == tag {
            return holder
        }
        return nil
    }

    private func mergeEmployee(
        _ row: RemoteEmployee,
        index: inout EmployeeIndex,
        pendingDeletes: Set<UUID>
    ) -> RowOutcome {
        if pendingDeletes.contains(row.id) {
            report.keptLocal += 1
            return .keptLocal
        }
        let local = index.byID[row.id]

        if let local, local.needsSync {
            // Unsent local edit: never overwritten by the pull. The one
            // thing taken from the server is a real card number replacing a
            // local `PENDING:` placeholder (or, if that card is held by
            // someone else here, a recorded conflict) — so the eventual push
            // can't write a placeholder over the portal's real card.
            report.keptLocal += 1
            let remoteTag = (row.rfidTag ?? "").trimmingCharacters(in: .whitespaces)
            if row.deletedAt == nil, !remoteTag.isEmpty, remoteTag != local.rfidTag,
               !local.hasAssignedCard, !remoteTag.hasPrefix(Employee.pendingTagPrefix) {
                if let holder = holderOfTag(remoteTag, otherThan: local.id, index: index) {
                    recordConflict(employee: local, remoteTag: remoteTag, holder: holder)
                } else {
                    index.remove(local)
                    local.rfidTag = remoteTag
                    index.insert(local)
                    report.modelWrites += 1
                }
            }
            return .keptLocal
        }

        if row.deletedAt != nil {
            guard let local else { return .applied }
            // Deleting the employee cascades to every punch they own. If any
            // of those punches still owes the server a push, the tombstone
            // waits (and holds the watermark, since uploading a punch does
            // not re-stamp the employee row).
            if local.punchLogs.contains(where: { $0.needsSync }) {
                return .deferred(.deferredTombstone)
            }
            let photo = local.photoFileName
            index.remove(local)
            context.delete(local)
            removeConflict(for: row.id)
            report.modelWrites += 1
            if !photo.isEmpty { PhotoStorage.delete(fileName: photo) }
            return .applied
        }

        guard let remoteUpdatedAt = row.updatedAt else { return .deferred(.missingFields) }

        if let local {
            if apply(row, to: local, updatedAt: remoteUpdatedAt, index: &index) {
                report.modelWrites += 1
            }
            return .applied
        }

        // New to this iPad. The local schema requires a unique, non-empty
        // tag; an employee without a card gets a `PENDING:` placeholder, and
        // one whose card is already held here gets a placeholder *plus* a
        // recorded conflict, so the push keeps sending the server's tag.
        let remoteTag = (row.rfidTag ?? "").trimmingCharacters(in: .whitespaces)
        var holder: Employee?
        var tag = remoteTag
        if tag.isEmpty {
            tag = Employee.makePendingTag()
        } else if let existing = holderOfTag(tag, otherThan: row.id, index: index) {
            holder = existing
            tag = Employee.makePendingTag()
        }
        let employee = Employee(
            rfidTag: tag,
            firstName: row.firstName ?? "",
            lastName: row.lastName ?? "",
            email: row.email ?? "",
            photoFileName: "",
            pin: row.pin ?? "",
            role: row.jobTitle ?? "",
            isActive: row.isActive ?? true,
            profileRole: EmployeeRole(rawValue: row.profileRole ?? "") ?? .instructor
        )
        employee.id = row.id
        employee.createdAt = row.createdAt ?? Date()
        employee.updatedAt = remoteUpdatedAt
        employee.needsSync = false
        context.insert(employee)
        index.insert(employee)
        report.modelWrites += 1
        if let holder { recordConflict(employee: employee, remoteTag: remoteTag, holder: holder) }
        return .applied
    }

    /// Applies a server row to an existing, clean employee, writing only
    /// fields that actually differ. Returns whether anything changed.
    private func apply(
        _ row: RemoteEmployee,
        to employee: Employee,
        updatedAt: Date,
        index: inout EmployeeIndex
    ) -> Bool {
        var changed = false
        func assign<V: Equatable>(_ keyPath: ReferenceWritableKeyPath<Employee, V>, _ value: V) {
            if employee[keyPath: keyPath] != value {
                employee[keyPath: keyPath] = value
                changed = true
            }
        }

        let remoteTag = (row.rfidTag ?? "").trimmingCharacters(in: .whitespaces)
        if !remoteTag.isEmpty {
            if remoteTag == employee.rfidTag {
                removeConflict(for: employee.id)
            } else if let holder = holderOfTag(remoteTag, otherThan: employee.id, index: index) {
                // Keep the local tag, and do NOT mark the row dirty: pushing
                // our value would overwrite the portal's real card number.
                // The conflict record makes every later push send the
                // server's tag instead.
                recordConflict(employee: employee, remoteTag: remoteTag, holder: holder)
            } else {
                index.remove(employee)
                assign(\.rfidTag, remoteTag)
                index.insert(employee)
                removeConflict(for: employee.id)
            }
        }
        if let value = row.firstName { assign(\.firstName, value) }
        if let value = row.lastName { assign(\.lastName, value) }
        if let value = row.email { assign(\.email, value) }
        if let value = row.pin { assign(\.pin, value) }
        if let value = row.jobTitle { assign(\.role, value) }
        if let raw = row.profileRole, let role = EmployeeRole(rawValue: raw) {
            assign(\.profileRoleRaw, role.rawValue)
        }
        if let value = row.isActive { assign(\.isActive, value) }
        if let value = row.createdAt { assign(\.createdAt, value) }
        assign(\.updatedAt, updatedAt)
        assign(\.needsSync, false)
        return changed
    }

    // MARK: RFID conflicts

    func recordConflict(employee: Employee, remoteTag: String, holder: Employee) {
        let now = Date()
        store.update { state in
            if let i = state.conflicts.firstIndex(where: { $0.employeeID == employee.id }) {
                if state.conflicts[i].remoteTag != remoteTag {
                    state.conflicts[i].remoteTag = remoteTag
                    state.conflicts[i].localTagAtDetection = employee.rfidTag
                }
                state.conflicts[i].holderID = holder.id
                state.conflicts[i].holderName = holder.displayName
                state.conflicts[i].employeeName = employee.displayName
                state.conflicts[i].lastSeenAt = now
            } else {
                state.conflicts.append(RFIDConflict(
                    employeeID: employee.id,
                    employeeName: employee.displayName,
                    remoteTag: remoteTag,
                    localTagAtDetection: employee.rfidTag,
                    holderID: holder.id,
                    holderName: holder.displayName,
                    detectedAt: now,
                    lastSeenAt: now
                ))
            }
        }
    }

    func removeConflict(for employeeID: UUID) {
        guard store.state.conflicts.contains(where: { $0.employeeID == employeeID }) else { return }
        store.update { $0.conflicts.removeAll { $0.employeeID == employeeID } }
    }

    /// Closes conflicts whose two sides now agree: the employee is gone, the
    /// local tag already equals the server's, an admin deliberately changed
    /// the card on this iPad (their edit wins on the next push), or the
    /// holder released the card — in which case the server's tag is adopted
    /// locally without marking the row dirty.
    func reconcileConflicts() throws {
        guard !store.state.conflicts.isEmpty else { return }
        var index = try makeEmployeeIndex()
        var open: [RFIDConflict] = []
        for var conflict in store.state.conflicts {
            guard let employee = index.byID[conflict.employeeID] else { continue }
            if employee.rfidTag == conflict.remoteTag { continue }
            if employee.rfidTag != conflict.localTagAtDetection { continue }
            if let holder = holderOfTag(conflict.remoteTag, otherThan: employee.id, index: index) {
                conflict.holderID = holder.id
                conflict.holderName = holder.displayName
                open.append(conflict)
                continue
            }
            index.remove(employee)
            employee.rfidTag = conflict.remoteTag
            index.insert(employee)
            report.modelWrites += 1
        }
        try saveIfNeeded()
        store.update { $0.conflicts = open }
    }

    // MARK: Punches

    func pullPunches() async throws {
        var touched: Set<UUID> = []
        try await pullTable(SupabaseTable.punches, as: RemotePunch.self, merge: { rows in
            let employees = try self.makeEmployeeIndex()
            let pendingDeletes = try self.pendingDeletionIDs()
            return try await self.mergePunches(rows, employees: employees, pendingDeletes: pendingDeletes, touched: &touched)
        }, afterSave: {
            // Per saved page that changed punches, so the clocked-in flag
            // matches the saved punches wherever the run stops. The
            // whole-store reconcile (open punches + employees) is cheaper
            // than faulting every touched employee's punch list.
            guard !touched.isEmpty else { return }
            try self.reconcileClockedInFlags()
            touched = []
        })
    }

    private func mergePunches(
        _ rows: [PageRow<RemotePunch>],
        employees: EmployeeIndex,
        pendingDeletes: Set<UUID>,
        touched: inout Set<UUID>
    ) async throws -> [RowOutcome] {
        let ids = rows.compactMap { $0.value?.id ?? $0.key?.id }
        let existing = try context.fetch(FetchDescriptor<PunchLog>(predicate: #Predicate { ids.contains($0.id) }))
        var locals = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var outcomes: [RowOutcome] = []
        outcomes.reserveCapacity(rows.count)
        for (n, row) in rows.enumerated() {
            if n > 0, n % Self.mergeYieldStride == 0 { await Task.yield() }
            guard let remote = row.value else {
                outcomes.append(.deferred(.undecodable))
                continue
            }
            if pendingDeletes.contains(remote.id) {
                report.keptLocal += 1
                outcomes.append(.keptLocal)
                continue
            }
            let local = locals[remote.id].flatMap { $0.isDeleted ? nil : $0 }

            if let local, local.needsSync {
                // Unsent clock-out / classes-taught edit: never overwritten,
                // never silently marked clean.
                report.keptLocal += 1
                outcomes.append(.keptLocal)
                continue
            }

            if remote.deletedAt != nil {
                if let local {
                    if let id = local.employee?.id { touched.insert(id) }
                    locals.removeValue(forKey: remote.id)
                    context.delete(local)
                    report.modelWrites += 1
                }
                outcomes.append(.applied)
                continue
            }

            guard let remoteUpdatedAt = remote.updatedAt, let clockIn = remote.clockInAt else {
                outcomes.append(.deferred(.missingFields))
                continue
            }
            let owner = remote.employeeID.flatMap { employees.byID[$0] }.flatMap { $0.isDeleted ? nil : $0 }

            if let local {
                var reassigned = false
                if let employeeID = remote.employeeID, local.employee?.id != employeeID {
                    guard let owner else {
                        // Don't half-apply a punch to the wrong person.
                        outcomes.append(.deferred(.missingEmployee))
                        continue
                    }
                    if let previous = local.employee?.id { touched.insert(previous) }
                    local.employee = owner
                    reassigned = true
                }
                if apply(remote, to: local, clockIn: clockIn, updatedAt: remoteUpdatedAt) || reassigned {
                    report.modelWrites += 1
                    if let id = local.employee?.id { touched.insert(id) }
                }
                outcomes.append(.applied)
            } else {
                // A punch whose employee isn't here yet is deferred, not
                // invented; the watermark waits for it.
                guard let owner else {
                    outcomes.append(.deferred(.missingEmployee))
                    continue
                }
                let log = PunchLog(employee: owner, clockInTime: clockIn)
                log.id = remote.id
                _ = apply(remote, to: log, clockIn: clockIn, updatedAt: remoteUpdatedAt)
                context.insert(log)
                locals[remote.id] = log
                touched.insert(owner.id)
                report.modelWrites += 1
                outcomes.append(.applied)
            }
        }
        return outcomes
    }

    private func apply(_ row: RemotePunch, to log: PunchLog, clockIn: Date, updatedAt: Date) -> Bool {
        var changed = false
        func assign<V: Equatable>(_ keyPath: ReferenceWritableKeyPath<PunchLog, V>, _ value: V) {
            if log[keyPath: keyPath] != value {
                log[keyPath: keyPath] = value
                changed = true
            }
        }
        assign(\.clockInTime, clockIn)
        assign(\.clockOutTime, row.clockOutAt)
        assign(\.wasForcedOut, row.wasForcedOut ?? false)
        if let raw = row.shiftRole, let role = ShiftRole(rawValue: raw) {
            assign(\.shiftRoleRaw, role.rawValue)
        }
        assign(\.scheduledClasses, row.scheduledClasses ?? 0)
        assign(\.actualClassesTaught, row.actualClassesTaught ?? 0)
        if let source = row.source, !source.isEmpty { assign(\.originSource, source) }
        assign(\.note, row.note ?? "")
        assign(\.updatedAt, updatedAt)
        assign(\.needsSync, false)
        return changed
    }

    /// `isCurrentlyClockedIn` is derived data and must equal "has an open
    /// punch". Two fetches (open punches, employees) — cheap at this
    /// studio's size. Run after every saved punch page that changed
    /// punches, at the end of every sync run wherever it stopped, and at
    /// launch. Purely local bookkeeping: never marks a row dirty.
    func reconcileClockedInFlags() throws {
        let open = try context.fetch(FetchDescriptor<PunchLog>(predicate: #Predicate { $0.clockOutTime == nil }))
        let openOwners = Set(open.compactMap { $0.isDeleted ? nil : $0.employee?.id })
        for employee in try context.fetch(FetchDescriptor<Employee>()) where !employee.isDeleted {
            let shouldBeIn = openOwners.contains(employee.id)
            if employee.isCurrentlyClockedIn != shouldBeIn {
                employee.isCurrentlyClockedIn = shouldBeIn
                report.modelWrites += 1
            }
        }
        try saveIfNeeded()
    }

    // MARK: Messages

    /// Messages are a small full snapshot (active rows only), diffed into the
    /// local cache so an unchanged set causes no writes. A deactivated
    /// message disappears because it is absent from the snapshot.
    func pullMessages() async throws {
        let cap = 1000
        let rows = try await api.fetchPage(RemoteMessage.self, table: SupabaseTable.messages, query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "is_active", value: "eq.true"),
            URLQueryItem(name: "order", value: "sort_order.asc,id.asc"),
            URLQueryItem(name: "limit", value: String(cap)),
        ])
        let truncated = rows.count >= cap
        let decoded = rows.compactMap(\.value).filter { $0.isActive ?? true }
        report.unreadableRows += rows.count - rows.compactMap(\.value).count
        report.pulled += rows.count

        let cached = try context.fetch(FetchDescriptor<KioskMessage>())
        var byID = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var keep: Set<UUID> = []

        for row in decoded {
            keep.insert(row.id)
            let audience = (MessageAudience(rawValue: row.audience ?? "") ?? .all).rawValue
            if let message = byID[row.id] {
                var changed = false
                func assign<V: Equatable>(_ keyPath: ReferenceWritableKeyPath<KioskMessage, V>, _ value: V) {
                    if message[keyPath: keyPath] != value {
                        message[keyPath: keyPath] = value
                        changed = true
                    }
                }
                assign(\.title, row.title ?? "")
                assign(\.body, row.body ?? "")
                assign(\.audienceRaw, audience)
                assign(\.targetEmployeeID, row.employeeID)
                assign(\.startsOn, row.startsOn)
                assign(\.endsOn, row.endsOn)
                assign(\.isActive, true)
                assign(\.sortOrder, row.sortOrder ?? 0)
                if changed { report.modelWrites += 1 }
            } else {
                let message = KioskMessage(
                    id: row.id,
                    title: row.title ?? "",
                    body: row.body ?? "",
                    audience: MessageAudience(rawValue: audience) ?? .all,
                    targetEmployeeID: row.employeeID,
                    startsOn: row.startsOn,
                    endsOn: row.endsOn,
                    isActive: true,
                    sortOrder: row.sortOrder ?? 0
                )
                context.insert(message)
                byID[row.id] = message
                report.modelWrites += 1
            }
        }
        // Never prune from a snapshot we know is incomplete.
        if !truncated {
            for message in cached where !keep.contains(message.id) {
                context.delete(message)
                report.modelWrites += 1
            }
        }
        try saveIfNeeded()
    }
}
