import SwiftUI

// Building blocks for the Cloud Sync admin screen. Kept out of
// AdminSyncView so that file stays a readable top-level layout.

// MARK: - Shared row + formatting

struct SyncInfoRow: View {
    let icon: String
    let title: String
    let value: String
    var tint: Color = Theme.text

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Theme.textFaint)
                .frame(width: 26)
            Text(title)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textMuted)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .foregroundStyle(tint)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
        }
    }
}

enum SyncFormat {
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return f
    }()

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    static func stamp(_ date: Date?, now: Date) -> String {
        guard let date else { return "Never" }
        return "\(stampFormatter.string(from: date)) · \(relativeFormatter.localizedString(for: date, relativeTo: now))"
    }

    static func age(_ date: Date?, now: Date) -> String {
        guard let date else { return "—" }
        return DurationFormat.short(now.timeIntervalSince(date))
    }

    static func tableName(_ table: String) -> String {
        switch table {
        case SupabaseTable.employees: "Employee"
        case SupabaseTable.punches: "Punch"
        case SupabaseTable.receipts: "Read receipt"
        case SupabaseTable.deletions: "Deletion"
        default: table
        }
    }
}

private func sectionLabel(_ text: String) -> some View {
    Text(text)
        .font(.system(size: 11, weight: .heavy, design: .rounded))
        .tracking(2)
        .foregroundStyle(Theme.textFaint)
}

private func noteText(_ text: String) -> some View {
    Text(text)
        .font(.system(size: 12, weight: .medium, design: .rounded))
        .foregroundStyle(Theme.textFaint)
        .fixedSize(horizontal: false, vertical: true)
}

private struct IssueRow: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String
    let footnote: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(Circle().fill(tint.opacity(0.14)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                Text(detail)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Text(footnote)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textFaint)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.surfaceSubtle)
        )
    }
}

// MARK: - Activity

/// Last attempt vs last success, the failing stage and error, consecutive
/// failures, auth back-off and what the last run moved.
struct SyncActivityCard: View {
    @Environment(SyncEngine.self) private var syncEngine
    let now: Date

    var body: some View {
        let state = syncEngine.persisted
        DashboardCard("Activity") {
            VStack(alignment: .leading, spacing: 12) {
                SyncInfoRow(icon: "clock.arrow.circlepath", title: "Last attempt",
                            value: SyncFormat.stamp(state.lastAttemptAt, now: now))
                SyncInfoRow(icon: "checkmark.seal.fill", title: "Last success",
                            value: SyncFormat.stamp(state.lastSuccessAt, now: now),
                            tint: state.lastSuccessAt == nil ? Theme.danger : Theme.text)
                SyncInfoRow(icon: "flag.fill", title: "Last result",
                            value: outcomeText(state.lastOutcome))
                if state.consecutiveFailures > 0 {
                    SyncInfoRow(icon: "exclamationmark.arrow.circlepath", title: "Consecutive failed syncs",
                                value: "\(state.consecutiveFailures)", tint: Theme.danger)
                }
                if let until = syncEngine.authRetryAfter, until > now {
                    SyncInfoRow(icon: "hourglass", title: "Sign-in retry paused",
                                value: "for \(DurationFormat.short(until.timeIntervalSince(now)))", tint: Theme.danger)
                }
                if let run = syncEngine.lastRun {
                    SyncInfoRow(icon: "arrow.up.arrow.down.circle", title: "Last run",
                                value: "↑\(run.pushed)  ↓\(run.pulled)  changed \(run.modelWrites)")
                    if run.waitingOnEmployee > 0 {
                        SyncInfoRow(icon: "person.badge.clock", title: "Punches waiting on their employee",
                                    value: "\(run.waitingOnEmployee)", tint: Theme.gold)
                    }
                    if run.keptLocal > 0 {
                        SyncInfoRow(icon: "lock.ipad", title: "Kept this iPad's unsent version",
                                    value: "\(run.keptLocal)")
                    }
                    if run.unreadableRows > 0 {
                        SyncInfoRow(icon: "questionmark.circle", title: "Unreadable rows (last run)",
                                    value: "\(run.unreadableRows)", tint: Theme.danger)
                    }
                }

                if !state.lastFailures.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(state.lastFailures.enumerated()), id: \.offset) { _, failure in
                            failureBanner(failure)
                        }
                    }
                }
            }
        }
    }

    private func outcomeText(_ outcome: RunOutcome?) -> String {
        switch outcome {
        case .ok?: "All stages succeeded"
        case .partial?: "Partial — see below"
        case .failed?: "Failed"
        case .offline?: "Offline"
        case nil: "—"
        }
    }

    private func failureBanner(_ failure: StageFailure) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Theme.danger)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(failure.stage.displayName) · \(SyncFormat.stamp(failure.at, now: now))")
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.danger)
                Text(failure.message)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.danger.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.danger.opacity(0.28), lineWidth: 1)
                )
        )
    }
}

// MARK: - Issues (held rows, card conflicts, deferred rows)

struct SyncIssuesCard: View {
    @Environment(SyncEngine.self) private var syncEngine
    let now: Date

    private static let listLimit = 20

    var body: some View {
        let state = syncEngine.persisted
        let hasIssues = !state.quarantine.isEmpty || !state.conflicts.isEmpty
            || !state.skipped.isEmpty || syncEngine.pending.orphanPunches > 0

        DashboardCard("Needs a Look") {
            VStack(alignment: .leading, spacing: 16) {
                if !hasIssues {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                        Text("Nothing is held back, skipped or in conflict.")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                    }
                }

                if !state.quarantine.isEmpty { quarantineSection(state.quarantine) }
                if !state.conflicts.isEmpty { conflictSection(state.conflicts) }
                if !state.skipped.isEmpty { skippedSection(state.skipped) }
                if syncEngine.pending.orphanPunches > 0 {
                    IssueRow(
                        icon: "person.crop.circle.badge.questionmark", tint: Theme.danger,
                        title: "\(syncEngine.pending.orphanPunches) punch\(syncEngine.pending.orphanPunches == 1 ? "" : "es") with no employee",
                        detail: "These belong to an employee that no longer exists on this iPad, so the server can't accept them.",
                        footnote: "Not counted as waiting to upload."
                    )
                }
            }
        }
    }

    private func quarantineSection(_ rows: [QuarantinedRow]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionLabel("HELD BACK BY THE SERVER · \(rows.count)")
                Spacer()
                Button {
                    Feedback.tap()
                    Task { await syncEngine.syncNow() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .heavy, design: .rounded))
                }
                .foregroundStyle(Theme.text)
                .disabled(syncEngine.isSyncing)
                .opacity(syncEngine.isSyncing ? 0.5 : 1)
            }
            ForEach(rows.prefix(Self.listLimit)) { row in
                IssueRow(
                    icon: "tray.full.fill", tint: Theme.danger,
                    title: "\(SyncFormat.tableName(row.table)) · \(row.label)",
                    detail: "HTTP \(row.status): \(row.body)",
                    footnote: "First seen \(SyncFormat.stamp(row.firstSeenAt, now: now)) · \(row.attempts) attempt\(row.attempts == 1 ? "" : "s") · id \(row.rowID.uuidString.prefix(8))"
                )
            }
            if rows.count > Self.listLimit { noteText("…and \(rows.count - Self.listLimit) more.") }
            noteText("Everything else keeps uploading. Held rows stay on this iPad and are retried every 15 minutes and on every Sync Now.")
        }
    }

    private func conflictSection(_ conflicts: [RFIDConflict]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("CARD NUMBER CONFLICTS · \(conflicts.count)")
            ForEach(conflicts.prefix(Self.listLimit)) { conflict in
                IssueRow(
                    icon: "creditcard.trianglebadge.exclamationmark", tint: Theme.gold,
                    title: conflict.employeeName,
                    detail: "The portal gives card \(conflict.remoteTag) to \(conflict.employeeName), but on this iPad that card belongs to \(conflict.holderName).",
                    footnote: "Since \(SyncFormat.stamp(conflict.detectedAt, now: now)). The portal's card number is kept; this clears itself once the two agree."
                )
            }
            if conflicts.count > Self.listLimit { noteText("…and \(conflicts.count - Self.listLimit) more.") }
        }
    }

    private func skippedSection(_ rows: [SkippedRow]) -> some View {
        let grouped = Dictionary(grouping: rows) { "\(SyncFormat.tableName($0.table))|\($0.reason.rawValue)" }
        return VStack(alignment: .leading, spacing: 10) {
            sectionLabel("WAITING TO DOWNLOAD · \(rows.count)")
            ForEach(grouped.keys.sorted(), id: \.self) { key in
                let group = grouped[key] ?? []
                let sample = group[0]
                let parked = group.filter { $0.runs >= SyncEngine.parkAfterRuns }.count
                IssueRow(
                    icon: "arrow.down.circle.dotted", tint: Theme.tan,
                    title: "\(group.count) \(SyncFormat.tableName(sample.table).lowercased())\(group.count == 1 ? "" : "s")",
                    detail: sample.reason.displayName,
                    footnote: "Oldest \(SyncFormat.stamp(group.map(\.firstSeenAt).min(), now: now))"
                        + (parked > 0 ? " · \(parked) now retried individually" : " · retried every sync")
                )
            }
        }
    }
}

// MARK: - Device

struct SyncDeviceCard: View {
    @Environment(SyncEngine.self) private var syncEngine
    @State private var labelDraft = ""

    var body: some View {
        DashboardCard("This iPad") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("DEVICE LABEL")
                    HStack(spacing: 10) {
                        TextField("e.g. Mural Park front desk", text: $labelDraft)
                            .textInputAutocapitalization(.words)
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .tint(Theme.gold)
                            .padding(.vertical, 8)
                            .overlay(Rectangle().fill(Theme.surfaceStroke).frame(height: 1.5), alignment: .bottom)
                            .submitLabel(.done)
                            .onSubmit(save)
                        Button("Save", action: save)
                            .font(.system(size: 14, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .disabled(labelDraft.trimmingCharacters(in: .whitespaces) == syncEngine.deviceLabel)
                    }
                }
                SyncInfoRow(icon: "number", title: "Kiosk ID", value: syncEngine.kioskID)
                SyncInfoRow(icon: "app.badge", title: "App version", value: SupabaseConfig.appVersion)
                SyncInfoRow(icon: "ipad", title: "Device", value: "\(SupabaseConfig.deviceModel) · \(SupabaseConfig.osVersion)")
                SyncInfoRow(icon: syncEngine.isOnline ? "wifi" : "wifi.slash", title: "Network",
                            value: syncEngine.isOnline ? "Online" : "Offline",
                            tint: syncEngine.isOnline ? Theme.success : Theme.danger)
                SyncInfoRow(icon: "lock.fill", title: "Password stored in",
                            value: storageText(syncEngine.passwordStorage))
                noteText("The label and kiosk ID are sent with every status heartbeat so the portal can tell iPads apart.")
            }
        }
        .onAppear { labelDraft = syncEngine.deviceLabel }
    }

    private func save() {
        Feedback.tap()
        syncEngine.setDeviceLabel(labelDraft)
        labelDraft = syncEngine.deviceLabel
    }

    private func storageText(_ location: CredentialLocation) -> String {
        switch location {
        case .keychain: "Keychain"
        case .userDefaults: "App settings (Keychain unavailable)"
        case .none: "Not set"
        }
    }
}
