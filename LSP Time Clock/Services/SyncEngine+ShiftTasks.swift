import Foundation
import SwiftData

// MARK: - Shift tasks
//
// The coordinators' assigned-task plan (pull) and their clock-out sign-offs
// (push), through the studio ops kiosk RPCs.
//
// Both are quiet on purpose. The functions may not be deployed yet (404),
// the account may lack the module (`forbidden`), or the studio may have no
// manual (`no-manual`): none of that is the kiosk's problem, so nothing here
// records a stage failure, touches health, or shows an error. A failed plan
// fetch keeps the previous cache; a sign-off that can't go up stays queued.

extension SyncEngine {

    /// Pull stage: refresh the cached plan. Any failure is silent.
    func pullShiftPlan() async {
        guard let data = try? await api.rpc(
            SupabaseRPC.shiftPlan,
            params: ShiftPlanParams(slug: SupabaseConfig.studioOpsSlug)
        ) else { return }
        adoptShiftPlan(data)
    }

    /// Best-effort refresh for the clock-out screen: gives up after
    /// `timeout` seconds so the card never waits on the network. The cache
    /// on screen is used either way.
    func refreshShiftPlan(timeout: TimeInterval) async {
        guard credentials.isConfigured, isOnline else { return }
        let api = self.api
        let fetch = Task {
            try await api.rpc(
                SupabaseRPC.shiftPlan,
                params: ShiftPlanParams(slug: SupabaseConfig.studioOpsSlug)
            )
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(timeout))
            fetch.cancel()
        }
        defer { deadline.cancel() }
        guard let data = try? await fetch.value else { return }
        adoptShiftPlan(data)
    }

    /// The idle screen's light refresh, so ticks made on phones show on the
    /// iPad. Does nothing while another one (or a sync run, which pulls the
    /// plan too) is in flight, when sync is not set up or the kiosk is
    /// offline, or when the cached plan is younger than `olderThan` seconds.
    func refreshShiftPlanIfStale(olderThan: TimeInterval, timeout: TimeInterval, now: Date = Date()) async {
        guard !isRefreshingShiftPlan, !isSyncing, credentials.isConfigured, isOnline else { return }
        if let plan = shiftPlan, ShiftTasks.isUsable(plan, now: now),
           now.timeIntervalSince(plan.fetchedAt) < olderThan {
            return
        }
        isRefreshingShiftPlan = true
        defer { isRefreshingShiftPlan = false }
        await refreshShiftPlan(timeout: timeout)
    }

    private func adoptShiftPlan(_ data: Data) {
        guard let plan = ShiftTasks.decodePlan(data) else { return }
        shiftPlanStore.save(plan)
        if plan != shiftPlan { shiftPlan = plan }
    }

    /// How long a "function not found" on the mid-shift save keeps drafts
    /// from being tried again.
    static let shiftTickRetryInterval: TimeInterval = 5 * 60

    /// Push stage: send each queued sign-off once its punch is on the
    /// server, oldest first. Mid-shift drafts go through
    /// `studio_ops_kiosk_tick`, final rows through `studio_ops_kiosk_signoff`.
    ///
    /// For one punch the draft always goes first: a final row waits while a
    /// draft of its punch is still queued, because the server ignores
    /// `p_undone` once the run is signed off. Stops at the first answer that
    /// says "not now" (no module, no manual, offline, 5xx): every other row
    /// would get the same answer. A missing tick function (404, not on the
    /// server yet) is different: drafts stay queued and are not tried again
    /// in this run or for `shiftTickRetryInterval`, while final rows of
    /// other punches still go.
    func pushShiftSignoffs(now: Date = Date()) async {
        let queued = (try? context.fetch(FetchDescriptor<ShiftSignoff>(
            predicate: #Predicate { $0.needsSync == true },
            sortBy: [SortDescriptor(\.signedAt)]
        ))) ?? []
        guard !queued.isEmpty else { return }
        // The server refuses a punch it doesn't have yet (`bad-punch`, which
        // is final), so a sign-off waits while its punch is still unsent.
        let unsentPunches = Set(((try? context.fetch(FetchDescriptor<PunchLog>(
            predicate: #Predicate { $0.needsSync == true }
        ))) ?? []).map(\.id))
        let signedOffPunches = Set(((try? context.fetch(FetchDescriptor<ShiftSignoff>(
            predicate: #Predicate { $0.isFinal == true }
        ))) ?? []).map(\.punchID))
        var waitingDrafts = Set(queued.filter { !$0.isFinal }.map(\.punchID))
        var tickMissing = (shiftTickUnavailableUntil.map { now < $0 }) ?? false

        for signoff in queued where !unsentPunches.contains(signoff.punchID) {
            if Task.isCancelled { return }

            guard !signoff.isFinal else {
                if waitingDrafts.contains(signoff.punchID) { continue }
                let params = ShiftSignoffParams(signoff: signoff, slug: SupabaseConfig.studioOpsSlug)
                let sentVersion = signoff.signedAt
                guard let data = try? await api.rpc(SupabaseRPC.shiftSignoff, params: params) else { return }
                if signoff.isDeleted || signoff.modelContext == nil || signoff.signedAt != sentVersion { continue }
                switch ShiftTasks.signoffOutcome(data) {
                case .accepted:
                    signoff.needsSync = false
                case .rejected(let reason):
                    signoff.needsSync = false
                    signoff.rejectedReason = reason
                case .retryLater:
                    return
                }
                try? context.save()
                continue
            }

            // An undo-only row next to its punch's final row: with no tick
            // function on the server those ticks never got there, so there
            // is nothing to take back and the final row (which already
            // leaves them out) may go.
            let undoOnlyBeforeFinal = signoff.isUndoOnly && signedOffPunches.contains(signoff.punchID)
            if tickMissing {
                if undoOnlyBeforeFinal { finishDraft(signoff, waiting: &waitingDrafts) }
                continue
            }

            let params = ShiftTickParams(signoff: signoff, slug: SupabaseConfig.studioOpsSlug)
            let sentVersion = signoff.signedAt
            let data: Data
            do {
                data = try await api.rpc(SupabaseRPC.shiftTick, params: params)
            } catch SupabaseError.http(let status, _) where status == 404 {
                tickMissing = true
                shiftTickUnavailableUntil = now.addingTimeInterval(Self.shiftTickRetryInterval)
                if signoff.isDeleted || signoff.modelContext == nil { continue }
                if undoOnlyBeforeFinal { finishDraft(signoff, waiting: &waitingDrafts) }
                continue
            } catch {
                return
            }
            // Folded away (clock-out) or saved again while the request was
            // out: leave it for the next run.
            if signoff.isDeleted || signoff.modelContext == nil || signoff.signedAt != sentVersion { continue }
            switch ShiftTasks.tickOutcome(data) {
            case .accepted(let result):
                let undone = signoff.undoneKeys
                signoff.needsSync = false
                signoff.undoneKeys = []
                if let plan = shiftPlan {
                    adoptShiftPlan(ShiftTasks.applyTick(plan, punchID: signoff.punchID, answer: result, undone: undone,
                                                        name: signoff.doneByName, savedAt: signoff.signedAt))
                }
                if undoOnlyBeforeFinal {
                    finishDraft(signoff, waiting: &waitingDrafts)
                } else {
                    waitingDrafts.remove(signoff.punchID)
                    try? context.save()
                }
            case .rejected(let reason):
                signoff.needsSync = false
                signoff.rejectedReason = reason
                if undoOnlyBeforeFinal {
                    finishDraft(signoff, waiting: &waitingDrafts)
                } else {
                    waitingDrafts.remove(signoff.punchID)
                    try? context.save()
                }
            case .retryLater:
                return
            }
        }
    }

    /// Deletes an undo-only draft whose punch is signed off, so the final
    /// row can go in the same run.
    private func finishDraft(_ draft: ShiftSignoff, waiting: inout Set<UUID>) {
        waiting.remove(draft.punchID)
        context.delete(draft)
        try? context.save()
    }

    /// Keeps the cached plan in line with an accepted mid-shift save until
    /// the next pull.
    private func adoptShiftPlan(_ plan: ShiftPlan) {
        shiftPlanStore.save(plan)
        if plan != shiftPlan { shiftPlan = plan }
    }
}

extension ShiftSignoffParams {
    /// The request for a stored final sign-off. The flags go through
    /// `ShiftPart` so a row holding both (an older build, a bad edit) is
    /// sent as closing, never as both.
    @MainActor
    init(signoff: ShiftSignoff, slug: String) {
        let part = ShiftPart(opened: signoff.opened, closing: signoff.closing)
        self.init(
            slug: slug,
            punchID: signoff.punchID,
            opened: part.opened,
            closing: part.closing,
            done: signoff.doneKeys,
            skipNote: signoff.note,
            at: signoff.signedAt,
            doneAt: signoff.doneAt
        )
    }
}

extension ShiftTickParams {
    /// The mid-shift save for a stored draft: its ticks, the ticks it takes
    /// back, and the time of the latest save. Never a shift choice or note.
    @MainActor
    init(signoff: ShiftSignoff, slug: String) {
        self.init(
            slug: slug,
            punchID: signoff.punchID,
            done: signoff.doneKeys,
            undone: signoff.undoneKeys,
            at: signoff.signedAt,
            doneAt: signoff.doneAt
        )
    }
}
