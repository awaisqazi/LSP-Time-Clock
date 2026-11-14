import SwiftUI
import SwiftData
import Combine

/// Cloud Sync control panel. In priority order: tell the admin whether the
/// iPad is talking to Supabase and what is waiting, show what (if anything)
/// needs a human, let them fix credentials, and give them a big obvious
/// button to force a run before they walk away with punches on the device.
struct AdminSyncView: View {
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var email: String = SupabaseConfig.deviceEmail
    @State private var password: String = ""
    @State private var isSigningIn = false
    @State private var askingRedownloadPIN = false
    @State private var now: Date = .now

    private let ticker = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    private var isCompact: Bool { hSizeClass == .compact }

    private var canSignIn: Bool {
        !email.trimmingCharacters(in: .whitespaces).isEmpty &&
        !password.isEmpty &&
        !isSigningIn
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                statusCard
                syncButton
                pendingGrid
                SyncIssuesCard(now: now)
                SyncActivityCard(now: now)
                SyncDeviceCard()
                credentialsCard
                recoveryCard
            }
            .padding(isCompact ? 16 : 24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle("Cloud Sync")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(ticker) { now = $0 }
        .onAppear {
            email = SupabaseConfig.deviceEmail
            syncEngine.refreshPendingCounts()
        }
        .sheet(isPresented: $askingRedownloadPIN) {
            PINConfirmationView(
                title: "Re-download Everything",
                subtitle: "Enter the admin PIN to re-read all employees and punches from the cloud. Nothing waiting to upload is lost.",
                onSuccess: {
                    askingRedownloadPIN = false
                    Task { await syncEngine.resetPullWatermarks() }
                },
                onCancel: { askingRedownloadPIN = false }
            )
        }
    }

    // MARK: - Status

    private var statusCard: some View {
        DashboardCard("Connection", trailing: AnyView(statusPill)) {
            VStack(alignment: .leading, spacing: 12) {
                Text(syncEngine.health.message)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                SyncInfoRow(
                    icon: "person.badge.key.fill",
                    title: "Kiosk account",
                    value: syncEngine.isConfigured ? syncEngine.accountEmail : "Not configured"
                )
                SyncInfoRow(
                    icon: "checkmark.seal.fill",
                    title: "Last successful sync",
                    value: SyncFormat.stamp(syncEngine.lastSyncAt, now: now)
                )
                Text("Punching never waits on the network. Anything that can't be uploaded stays queued on this iPad and goes up on the next successful sync.")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusPill: some View {
        let (label, tint): (String, Color) = {
            if syncEngine.isSyncing { return ("SYNCING", Theme.gold) }
            switch syncEngine.health.state {
            case .notConfigured: return ("NOT SET UP", Theme.textFaint)
            case .syncing: return ("SYNCING", Theme.gold)
            case .healthy: return ("CONNECTED", Theme.success)
            case .offline: return ("OFFLINE", Theme.tan)
            case .needsAttention: return ("NEEDS ATTENTION", Theme.danger)
            }
        }()

        return Text(label)
            .font(.system(size: 10, weight: .heavy, design: .rounded))
            .tracking(1.5)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
    }

    // MARK: - Sync now

    private var syncButton: some View {
        Button {
            Feedback.tap()
            Task { await syncEngine.syncNow() }
        } label: {
            HStack(spacing: 10) {
                if syncEngine.isSyncing {
                    ProgressView().tint(Theme.text)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 20, weight: .bold))
                }
                Text(syncEngine.isSyncing ? "Syncing…" : "Sync Now")
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(syncEngine.isSyncing || !syncEngine.isConfigured)
    }

    // MARK: - Pending

    private var pendingGrid: some View {
        let pending = syncEngine.pending
        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 200), spacing: 16)],
                spacing: 16
            ) {
                MetricTile(title: "Punches Queued", value: "\(pending.punches)", icon: "wave.3.right", tint: Theme.success)
                MetricTile(title: "Employees Queued", value: "\(pending.employees)", icon: "person.2.fill", tint: Theme.gold)
                MetricTile(title: "Read Receipts", value: "\(pending.receipts)", icon: "checkmark.message.fill", tint: Theme.tan)
                MetricTile(title: "Deletions Queued", value: "\(pending.deletions)", icon: "trash.fill", tint: Theme.danger)
            }
            if pending.total > 0 || pending.quarantined > 0 {
                Text(pendingFootnote(pending))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textFaint)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func pendingFootnote(_ pending: PendingSnapshot) -> String {
        var parts: [String] = []
        if pending.oldestPendingAt != nil {
            parts.append("Oldest change waiting: \(SyncFormat.age(pending.oldestPendingAt, now: now))")
        }
        if pending.quarantined > 0 { parts.append("\(pending.quarantined) held back (not counted above)") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Credentials

    private var credentialsCard: some View {
        DashboardCard("Device Credentials") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    fieldLabel("KIOSK EMAIL")
                    TextField("", text: $email)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.emailAddress)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .tint(Theme.gold)
                        .padding(.vertical, 8)
                        .overlay(underline, alignment: .bottom)
                }

                VStack(alignment: .leading, spacing: 6) {
                    fieldLabel("PASSWORD")
                    SecureField("", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .tint(Theme.gold)
                        .padding(.vertical, 8)
                        .overlay(underline, alignment: .bottom)
                }

                if let error = syncEngine.signInError {
                    Text(error)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    signIn()
                } label: {
                    Label(isSigningIn ? "Signing in…" : "Save & Sign In", systemImage: "key.fill")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!canSignIn)

                Text(storageNote)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Describes where the password actually lives right now.
    private var storageNote: String {
        let lead = "The password is checked before it is saved, so a typo never disconnects a working kiosk. It is never shown again."
        switch syncEngine.passwordStorage {
        case .keychain:
            return lead + " It is stored in this iPad's Keychain."
        case .userDefaults:
            return lead + " The Keychain refused it, so it is currently kept in this app's settings on this iPad; the app retries moving it to the Keychain on every launch."
        case .none:
            return lead + " It is stored in this iPad's Keychain once saved."
        }
    }

    // MARK: - Recovery

    private var recoveryCard: some View {
        DashboardCard("Recovery") {
            VStack(alignment: .leading, spacing: 12) {
                Text("If this iPad looks out of date compared with the portal, re-read every employee and punch from the cloud. Changes waiting to upload are kept and still win if they are newer.")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Feedback.tap()
                    askingRedownloadPIN = true
                } label: {
                    Label("Re-download Everything", systemImage: "icloud.and.arrow.down")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(syncEngine.isSyncing || !syncEngine.isConfigured)
            }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .heavy, design: .rounded))
            .tracking(2)
            .foregroundStyle(Theme.textFaint)
    }

    private var underline: some View {
        Rectangle()
            .fill(Theme.surfaceStroke)
            .frame(height: 1.5)
    }

    private func signIn() {
        let trimmed = email.trimmingCharacters(in: .whitespaces)
        let secret = password
        isSigningIn = true
        Task {
            await syncEngine.signIn(email: trimmed, password: secret)
            isSigningIn = false
            // Clear the field either way — a stale password sitting in a
            // text field on an unattended kiosk is a liability.
            password = ""
            if syncEngine.signInError == nil {
                Feedback.success()
            } else {
                Feedback.error()
            }
        }
    }
}
