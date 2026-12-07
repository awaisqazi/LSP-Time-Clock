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

    /// Push stage: send each queued sign-off once its punch is on the
    /// server. Stops at the first answer that says "not now" (missing
    /// function, no module, no manual, offline, 5xx): every other sign-off
    /// would get the same answer, so one request per run is enough.
    ///
    /// Mid-shift drafts (`isFinal == false`) are only sent when
    /// `sendDrafts` (`SupabaseConfig.midShiftSaveIsLive`), as a
    /// non-submitting save; an accepted draft is kept, since it still feeds
    /// the overlay and is folded into the final sign-off at clock-out.
    /// Otherwise drafts stay on the iPad untouched.
    func pushShiftSignoffs(sendDrafts: Bool = SupabaseConfig.midShiftSaveIsLive) async {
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

        for signoff in queued where !unsentPunches.contains(signoff.punchID) {
            if Task.isCancelled { return }
            if !signoff.isFinal && !sendDrafts { continue }
            let params = ShiftSignoffParams(signoff: signoff, slug: SupabaseConfig.studioOpsSlug)
            let sentVersion = signoff.signedAt
            guard let data = try? await api.rpc(SupabaseRPC.shiftSignoff, params: params) else { return }
            // A draft can be folded away (clock-out) or saved again while
            // the request was out; leave it for the next run.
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
        }
    }
}

extension ShiftSignoffParams {
    /// The request for a stored sign-off. The flags go through `ShiftPart`
    /// so a row holding both (an older build, a bad edit) is sent as
    /// closing, never as both. A mid-shift draft goes as a non-submitting
    /// save: `p_submit: false`, no shift choice, no note. A final sign-off
    /// never carries `p_submit`.
    @MainActor
    init(signoff: ShiftSignoff, slug: String) {
        let part: ShiftPart = signoff.isFinal ? ShiftPart(opened: signoff.opened, closing: signoff.closing) : .midDay
        self.init(
            slug: slug,
            punchID: signoff.punchID,
            opened: part.opened,
            closing: part.closing,
            done: signoff.doneKeys,
            skipNote: signoff.isFinal ? signoff.note : nil,
            at: signoff.signedAt,
            doneAt: signoff.doneAt,
            submit: signoff.isFinal ? nil : false
        )
    }
}
