import Foundation
import SwiftData

// MARK: - Push
//
// Quarantine contract
// -------------------
// A batch upsert that fails with a non-auth, row-level 4xx (400/409/413/422)
// is bisected until the offending row(s) are isolated. Those rows are
// quarantined — table, id, HTTP status/body, first-seen time — and every
// other row in the batch still uploads. Quarantined rows stay dirty locally,
// are excluded from normal batches, and are retried one at a time every
// `quarantineRetryInterval` and on any manual sync — employees first, so a
// punch held on its employee's FK clears in the same pass. Auth,
// transport, 5xx and schema-level errors are not row problems: they fail
// the stage (the rest of the run continues) and nothing is quarantined.

extension SyncEngine {

    static let batchSize = 200
    /// Extra requests a single stage may spend isolating bad rows. One bad
    /// row in a 200-row batch costs ~16; a systemic rejection hits the cap
    /// and fails the stage instead of quarantining the whole queue.
    static let isolationBudget = 64
    static let quarantineRetryInterval: TimeInterval = 15 * 60
    /// Route-level 404s a tombstone survives before it is written off.
    static let maxDeletionAttempts = 3

    struct IsolationResult {
        var accepted: Set<UUID> = []
        var rejected: [UUID: SupabaseError] = [:]
        /// Rows in a rejected sub-batch that the budget ran out before
        /// isolating. Left dirty for the next run — which starts with a
        /// fresh budget and without the rows isolated this time, so every
        /// run makes progress.
        var unresolved: Set<UUID> = []

        mutating func absorb(_ other: IsolationResult) {
            accepted.formUnion(other.accepted)
            rejected.merge(other.rejected) { first, _ in first }
            unresolved.formUnion(other.unresolved)
        }
    }

    // MARK: Bisecting upsert

    /// Never throws for row-level rejections: on budget exhaustion it
    /// returns what it learned (accepted / isolated / unresolved) so the
    /// caller can clear and quarantine those rows. Other errors (auth,
    /// transport, 5xx, schema) still throw and fail the stage; rows from
    /// sub-batches already accepted are simply re-sent next run (upserts
    /// are idempotent).
    func upsertIsolating<Row: Encodable & Sendable>(
        table: String,
        rows: [(id: UUID, row: Row)],
        budget: inout Int
    ) async throws -> IsolationResult {
        guard !rows.isEmpty else { return IsolationResult() }
        do {
            try await api.upsert(table: table, rows: rows.map(\.row), onConflict: "id")
            return IsolationResult(accepted: Set(rows.map(\.id)))
        } catch let error as SupabaseError where error.isRowLevelRejection {
            if rows.count == 1 {
                return IsolationResult(rejected: [rows[0].id: error])
            }
            guard budget >= 2 else {
                return IsolationResult(unresolved: Set(rows.map(\.id)))
            }
            budget -= 2
            let mid = rows.count / 2
            var result = try await upsertIsolating(table: table, rows: Array(rows[..<mid]), budget: &budget)
            result.absorb(try await upsertIsolating(table: table, rows: Array(rows[mid...]), budget: &budget))
            return result
        }
    }

    /// Records (non-fatally) that a stage ran out of isolation budget.
    func noteUnresolved(_ count: Int, stage: SyncStage) {
        guard count > 0 else { return }
        report.unresolvedRows += count
        report.failures.append(StageFailure(
            stage: stage,
            message: "The server rejected several rows; \(count) could not be checked this run and will be retried on the next sync. Rejected rows are listed under Needs a Look.",
            at: Date()
        ))
    }

    // MARK: Quarantine bookkeeping

    func quarantinedIDs(_ table: String) -> Set<UUID> {
        Set(store.state.quarantine.filter { $0.table == table }.map(\.rowID))
    }

    func quarantine(table: String, id: UUID, label: String, error: SupabaseError) {
        let now = Date()
        let entryID = "\(table)/\(id.uuidString)"
        let isNew = !store.state.quarantine.contains { $0.id == entryID }
        store.update { state in
            if let i = state.quarantine.firstIndex(where: { $0.id == entryID }) {
                state.quarantine[i].status = error.httpStatus ?? 0
                state.quarantine[i].body = error.httpBody
                state.quarantine[i].lastAttemptAt = now
                state.quarantine[i].attempts += 1
                state.quarantine[i].label = label
            } else {
                state.quarantine.append(QuarantinedRow(
                    table: table, rowID: id, label: label,
                    status: error.httpStatus ?? 0, body: error.httpBody,
                    firstSeenAt: now, lastAttemptAt: now, attempts: 1
                ))
            }
        }
        if isNew {
            quarantinedThisRun.insert(entryID)
            report.newlyQuarantined += 1
        }
    }

    func releaseQuarantine(table: String, id: UUID) {
        let entryID = "\(table)/\(id.uuidString)"
        guard store.state.quarantine.contains(where: { $0.id == entryID }) else { return }
        store.update { $0.quarantine.removeAll { $0.id == entryID } }
    }

    func shouldRetryQuarantine(manual: Bool) -> Bool {
        let held = store.state.quarantine.filter { !quarantinedThisRun.contains($0.id) }
        guard !held.isEmpty else { return false }
        if manual { return true }
        guard let last = store.state.lastQuarantineRetryAt else { return true }
        return Date().timeIntervalSince(last) >= Self.quarantineRetryInterval
    }

    // MARK: Payloads

    func employeePayload(_ employee: Employee, conflicts: [UUID: RFIDConflict]) -> EmployeePush {
        // While a card-number conflict is open (and nobody has deliberately
        // changed this employee's card on the iPad since), send the server's
        // tag: the local value may be a `PENDING:` placeholder or a card the
        // pull refused, and must never overwrite the portal's real number.
        var tag = employee.rfidTag
        if let conflict = conflicts[employee.id], employee.rfidTag == conflict.localTagAtDetection {
            tag = conflict.remoteTag
        }
        return EmployeePush(
            id: employee.id,
            // `PENDING:` placeholders otherwise travel through verbatim so
            // the portal can see who still needs a card handed to them.
            rfidTag: tag,
            firstName: employee.firstName,
            lastName: employee.lastName,
            email: employee.email,
            pin: employee.pin,
            jobTitle: employee.role,
            profileRole: employee.profileRoleRaw,
            isActive: employee.isActive,
            createdAt: employee.createdAt
        )
    }

    func punchPayload(_ log: PunchLog, employeeID: UUID) -> PunchPush {
        PunchPush(
            id: log.id,
            employeeID: employeeID,
            clockInAt: log.clockInTime,
            clockOutAt: log.clockOutTime,
            wasForcedOut: log.wasForcedOut,
            shiftRole: log.shiftRoleRaw,
            scheduledClasses: log.scheduledClasses,
            actualClassesTaught: log.actualClassesTaught,
            source: log.originSource,
            note: log.note,
            // PunchLog has no separate creation stamp; clock-in is the
            // moment the record came into existence, stable across re-pushes.
            createdAt: log.clockInTime
        )
    }

    func receiptPayload(_ receipt: MessageReceipt) -> ReceiptPush {
        ReceiptPush(
            id: receipt.id,
            messageID: receipt.messageID,
            employeeID: receipt.employeeID,
            punchID: receipt.punchID,
            seenAt: receipt.seenAt,
            acknowledgedAt: receipt.acknowledgedAt
        )
    }

    private var conflictsByEmployee: [UUID: RFIDConflict] {
        Dictionary(store.state.conflicts.map { ($0.employeeID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Deletions

    func pushDeletions() async throws {
        let queued = try context.fetch(
            FetchDescriptor<PendingDeletion>(sortBy: [SortDescriptor(\.queuedAt)])
        )
        let held = quarantinedIDs(SupabaseTable.deletions)
        let stamp = TombstonePush(deletedAt: Date())
        for item in queued where !held.contains(item.id) {
            if try await sendTombstone(item, stamp: stamp) { report.pushed += 1 }
        }
    }

    /// Returns true when the tombstone reached the server (item deleted).
    private func sendTombstone(_ item: PendingDeletion, stamp: TombstonePush) async throws -> Bool {
        let table = item.kind == .employee ? SupabaseTable.employees : SupabaseTable.punches
        do {
            try await api.patch(
                table: table,
                filter: [URLQueryItem(name: "id", value: "eq.\(item.entityID.uuidString.lowercased())")],
                payload: stamp
            )
        } catch SupabaseError.http(let status, _) where status == 404 {
            // Route-level 404 — the *table* looked missing, not the row (a
            // PATCH matching no rows returns 204). PostgREST answers this
            // way briefly after a schema deploy, so retry a couple of runs,
            // then write it off rather than block the queue forever.
            item.failedAttempts += 1
            if item.failedAttempts >= Self.maxDeletionAttempts { context.delete(item) }
            try context.save()
            return false
        } catch let error as SupabaseError where error.isRowLevelRejection {
            quarantine(
                table: SupabaseTable.deletions, id: item.id,
                label: "Delete \(item.kind.rawValue) \(item.entityID.uuidString.prefix(8))",
                error: error
            )
            return false
        }
        releaseQuarantine(table: SupabaseTable.deletions, id: item.id)
        context.delete(item)
        try context.save()
        return true
    }

    // MARK: Employees

    func pushEmployees() async throws {
        try reconcileConflicts()
        let dirty = try context.fetch(
            FetchDescriptor<Employee>(predicate: #Predicate { $0.needsSync == true })
        )
        let held = quarantinedIDs(SupabaseTable.employees)
        let sendable = dirty.filter { !held.contains($0.id) }
        guard !sendable.isEmpty else { return }

        let conflicts = conflictsByEmployee
        var budget = Self.isolationBudget
        var unresolved = 0
        for batch in chunk(sendable, size: Self.batchSize) {
            // Snapshot the stamps we are about to declare uploaded: an edit
            // saved while the request is in flight re-stamps the row and
            // must survive the flag clear below.
            let stamps = batch.map(\.updatedAt)
            let rows = batch.map { (id: $0.id, row: employeePayload($0, conflicts: conflicts)) }
            let result = try await upsertIsolating(table: SupabaseTable.employees, rows: rows, budget: &budget)
            for (employee, stamp) in zip(batch, stamps) {
                if result.accepted.contains(employee.id) {
                    if employee.updatedAt == stamp { employee.needsSync = false }
                    report.pushed += 1
                } else if let error = result.rejected[employee.id] {
                    quarantine(table: SupabaseTable.employees, id: employee.id,
                               label: employee.displayName, error: error)
                }
            }
            try context.save()
            unresolved += result.unresolved.count
        }
        noteUnresolved(unresolved, stage: .pushEmployees)
    }

    /// Employees whose punches must not be sent yet: held by the server, or
    /// still dirty after this run's employee upload (rejected, unresolved,
    /// or edited mid-request). Their punches would only FK-409 and be held.
    func employeesNotOnServerYet() throws -> Set<UUID> {
        let dirty = try context.fetch(FetchDescriptor<Employee>(predicate: #Predicate { $0.needsSync == true }))
        return Set(dirty.map(\.id)).union(quarantinedIDs(SupabaseTable.employees))
    }

    // MARK: Punches

    func pushPunches() async throws {
        let dirty = try context.fetch(
            FetchDescriptor<PunchLog>(predicate: #Predicate { $0.needsSync == true })
        )
        // An orphaned punch has no `employee_id` for the server's NOT NULL
        // FK; it is reported separately (`pending.orphanPunches`) rather
        // than counted as pending forever or poisoning a batch.
        let held = quarantinedIDs(SupabaseTable.punches)
        let blockedEmployees = try employeesNotOnServerYet()
        var waiting = 0
        let sendable = dirty.filter { log in
            guard let employeeID = log.employee?.id, !held.contains(log.id) else { return false }
            if blockedEmployees.contains(employeeID) {
                waiting += 1
                return false
            }
            return true
        }
        report.waitingOnEmployee = waiting
        guard !sendable.isEmpty else { return }

        var budget = Self.isolationBudget
        var unresolved = 0
        for batch in chunk(sendable, size: Self.batchSize) {
            let stamps = batch.map(\.updatedAt)
            let rows: [(id: UUID, row: PunchPush)] = batch.compactMap { log in
                guard let employeeID = log.employee?.id else { return nil }
                return (id: log.id, row: punchPayload(log, employeeID: employeeID))
            }
            let result = try await upsertIsolating(table: SupabaseTable.punches, rows: rows, budget: &budget)
            for (log, stamp) in zip(batch, stamps) {
                if result.accepted.contains(log.id) {
                    if log.updatedAt == stamp { log.needsSync = false }
                    report.pushed += 1
                } else if let error = result.rejected[log.id] {
                    let who = log.employee?.displayName ?? "Unknown"
                    quarantine(table: SupabaseTable.punches, id: log.id,
                               label: "\(who) · \(Self.shortStamp(log.clockInTime))", error: error)
                }
            }
            try context.save()
            unresolved += result.unresolved.count
        }
        noteUnresolved(unresolved, stage: .pushPunches)
    }

    // MARK: Receipts

    func pushReceipts() async throws {
        let dirty = try context.fetch(
            FetchDescriptor<MessageReceipt>(predicate: #Predicate { $0.needsSync == true })
        )
        guard !dirty.isEmpty else { return }
        let held = quarantinedIDs(SupabaseTable.receipts)
        // A receipt pointing at a punch (or employee) that is not on the
        // server yet would only FK-409 and be held; it waits for its punch.
        let unsentPunches = Set(try context.fetch(
            FetchDescriptor<PunchLog>(predicate: #Predicate { $0.needsSync == true })
        ).map(\.id))
        let blockedEmployees = try employeesNotOnServerYet()
        let sendable = try pruneOrphanedReceipts(dirty).filter { receipt in
            if held.contains(receipt.id) || blockedEmployees.contains(receipt.employeeID) { return false }
            if let punchID = receipt.punchID, unsentPunches.contains(punchID) { return false }
            return true
        }
        guard !sendable.isEmpty else { return }

        var budget = Self.isolationBudget
        var unresolved = 0
        for batch in chunk(sendable, size: Self.batchSize) {
            // What each row claimed at send time: tapping "Got it" re-dirties
            // an already-pushed receipt, and an ack landing mid-request must
            // not be cleared by the success path below.
            let sentAcks = batch.map(\.acknowledgedAt)
            let rows = batch.map { (id: $0.id, row: receiptPayload($0)) }
            // A 409 (typically an FK to a message the portal hard-deleted) is
            // isolated to the offending receipt(s), which are held — valid
            // receipts in the same batch upload normally and none is deleted.
            let result = try await upsertIsolating(table: SupabaseTable.receipts, rows: rows, budget: &budget)
            for (receipt, sentAck) in zip(batch, sentAcks) {
                if result.accepted.contains(receipt.id) {
                    if receipt.acknowledgedAt == sentAck { receipt.needsSync = false }
                    report.pushed += 1
                } else if let error = result.rejected[receipt.id] {
                    quarantine(table: SupabaseTable.receipts, id: receipt.id,
                               label: "Receipt \(Self.shortStamp(receipt.seenAt))", error: error)
                }
            }
            try context.save()
            unresolved += result.unresolved.count
        }
        noteUnresolved(unresolved, stage: .pushReceipts)
    }

    /// Drops receipts that can no longer satisfy the server's foreign keys
    /// because their *employee* is gone locally (deleted employees are
    /// tombstoned, never resurrected); a missing punch only loses the
    /// optional back-reference.
    private func pruneOrphanedReceipts(_ receipts: [MessageReceipt]) throws -> [MessageReceipt] {
        let employeeIDs = Set(try makeEmployeeIndex().byID.keys)
        let punchIDs = Set(receipts.compactMap(\.punchID))
        let existingPunches: Set<UUID>
        if punchIDs.isEmpty {
            existingPunches = []
        } else {
            let wanted = Array(punchIDs)
            existingPunches = Set(try context.fetch(
                FetchDescriptor<PunchLog>(predicate: #Predicate { wanted.contains($0.id) })
            ).map(\.id))
        }

        let survivors = receipts.filter { receipt in
            guard employeeIDs.contains(receipt.employeeID) else {
                context.delete(receipt)
                return false
            }
            if let punchID = receipt.punchID, !existingPunches.contains(punchID) {
                receipt.punchID = nil
            }
            return true
        }
        try saveIfNeeded()
        return survivors
    }

    // MARK: Quarantine retry

    func retryQuarantine() async throws {
        let order = [SupabaseTable.employees, SupabaseTable.punches, SupabaseTable.receipts, SupabaseTable.deletions]
        let entries = store.state.quarantine
            .filter { !quarantinedThisRun.contains($0.id) }
            .sorted { (order.firstIndex(of: $0.table) ?? 9) < (order.firstIndex(of: $1.table) ?? 9) }
        let conflicts = conflictsByEmployee

        for entry in entries {
            switch entry.table {
            case SupabaseTable.employees:
                let id = entry.rowID
                var descriptor = FetchDescriptor<Employee>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard let employee = try context.fetch(descriptor).first, employee.needsSync else {
                    releaseQuarantine(table: entry.table, id: id)
                    continue
                }
                let stamp = employee.updatedAt
                if try await retrySingle(entry, row: employeePayload(employee, conflicts: conflicts), label: employee.displayName) {
                    if employee.updatedAt == stamp { employee.needsSync = false }
                    report.releasedEmployees += 1
                }

            case SupabaseTable.punches:
                let id = entry.rowID
                var descriptor = FetchDescriptor<PunchLog>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard let log = try context.fetch(descriptor).first, log.needsSync,
                      let employeeID = log.employee?.id else {
                    releaseQuarantine(table: entry.table, id: id)
                    continue
                }
                // Its employee isn't on the server yet: retrying would only
                // FK-fail again. It is retried once the employee uploads.
                if try employeesNotOnServerYet().contains(employeeID) { continue }
                let stamp = log.updatedAt
                if try await retrySingle(entry, row: punchPayload(log, employeeID: employeeID), label: entry.label) {
                    if log.updatedAt == stamp { log.needsSync = false }
                }

            case SupabaseTable.receipts:
                let id = entry.rowID
                var descriptor = FetchDescriptor<MessageReceipt>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard let receipt = try context.fetch(descriptor).first, receipt.needsSync else {
                    releaseQuarantine(table: entry.table, id: id)
                    continue
                }
                let ack = receipt.acknowledgedAt
                if try await retrySingle(entry, row: receiptPayload(receipt), label: entry.label) {
                    if receipt.acknowledgedAt == ack { receipt.needsSync = false }
                }

            case SupabaseTable.deletions:
                let id = entry.rowID
                var descriptor = FetchDescriptor<PendingDeletion>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard let item = try context.fetch(descriptor).first else {
                    releaseQuarantine(table: entry.table, id: id)
                    continue
                }
                if try await sendTombstone(item, stamp: TombstonePush(deletedAt: Date())) {
                    report.released += 1
                    report.pushed += 1
                }

            default:
                releaseQuarantine(table: entry.table, id: entry.rowID)
            }
            try saveIfNeeded()
        }
        store.update { $0.lastQuarantineRetryAt = Date() }
    }

    /// One-row upsert of a held row. True when the server accepted it.
    private func retrySingle<Row: Encodable & Sendable>(
        _ entry: QuarantinedRow,
        row: Row,
        label: String
    ) async throws -> Bool {
        do {
            try await api.upsert(table: entry.table, rows: [row], onConflict: "id")
        } catch let error as SupabaseError where error.isRowLevelRejection {
            quarantine(table: entry.table, id: entry.rowID, label: label, error: error)
            return false
        }
        releaseQuarantine(table: entry.table, id: entry.rowID)
        report.released += 1
        report.pushed += 1
        return true
    }

    static func shortStamp(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
