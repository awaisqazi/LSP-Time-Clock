import SwiftUI
import SwiftData

/// Full-screen staff profile (replaces the dashboard in `ContentView`).
///
/// Layout, decided from real geometry via `LayoutModeReader`:
/// * Landscape — profile, classification and actions in a ~460 pt column
///   on the left; punch history fills the right and scrolls on its own, so
///   the actions never sit below a long history.
/// * Portrait — one centred column (max 760 pt): profile, classification,
///   actions as a two-across grid with the destructive pair grouped under
///   "Account", then history.
/// * Compact — the same column, buttons stacked.
///
/// Sheets and alerts hang off the root, outside the layout switch, so an
/// open sheet survives rotation.
struct EmployeeDetailView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext

    let employeeID: UUID

    @State private var employee: Employee?
    /// True once the lookup has run, so a missing person shows a message
    /// (with a way back) instead of an endless spinner.
    @State private var didLoad = false
    @State private var showingReplaceConfirm = false
    @State private var showingDeactivateConfirm = false
    @State private var showingActivateConfirm = false
    @State private var showingDeleteConfirm = false
    @State private var showingEdit = false
    @State private var showingAddPunch = false
    @State private var editingPunch: PunchLog?

    /// Mirror of `employee.profileRole` so the segmented control has
    /// something to bind to. We sync this from the model on appear and
    /// write back through `updateProfileRole(_:)` whenever the admin
    /// taps a different segment.
    @State private var profileRoleSelection: EmployeeRole = .instructor

    /// The dashboard section the admin came from — the back button returns
    /// there (it was hard-coded "Directory", a name used nowhere else).
    private var backTitle: String {
        (coordinator.adminSection ?? .overview).title
    }

    private var firstName: String {
        guard let employee else { return "them" }
        return employee.firstName.isEmpty ? employee.displayName : employee.firstName
    }

    var body: some View {
        ZStack {
            Theme.backgroundGradient.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                if let employee {
                    LayoutModeReader { mode, size in
                        switch mode {
                        case .landscape:
                            landscapeLayout(employee, size: size)
                        case .portrait, .compact:
                            stackedLayout(employee, compact: mode.isCompact)
                        }
                    }
                } else if didLoad {
                    missingState
                } else {
                    ProgressView()
                        .tint(Theme.text)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .tint(Theme.goldInk)
        .onAppear {
            let loaded = EmployeeLookup.byID(employeeID, in: modelContext)
            employee = loaded
            profileRoleSelection = loaded?.profileRole ?? .instructor
            didLoad = true
        }
        .onTapGesture { coordinator.userActivity() }
        .sheet(isPresented: $showingEdit, onDismiss: {
            // The Edit sheet can also flip profileRole, so re-sync the
            // inline picker to whatever was saved while it was open.
            if let employee {
                profileRoleSelection = employee.profileRole
            }
        }) {
            if let employee {
                EmployeeEditView(employee: employee)
            }
        }
        .sheet(isPresented: $showingAddPunch) {
            if let employee {
                ManualPunchAddView(prefilledEmployee: employee)
            }
        }
        .sheet(item: $editingPunch) { log in
            PunchLogEditView(log: log)
        }
        .alert("Has the lost card fee been collected?", isPresented: $showingReplaceConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Yes — Open Badge Station") {
                openBadgeStation()
            }
        } message: {
            Text("Badge Station will open with \(firstName) selected. Scan the replacement badge there — you'll confirm the old and new numbers before anything changes.")
        }
        .alert("Deactivate \(firstName)?", isPresented: $showingDeactivateConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Deactivate", role: .destructive) { deactivateEmployee() }
        } message: {
            Text("They will be hidden from the active roster and unable to clock in. If they're on the clock now, that shift is closed. Their punch history is kept and they can be reactivated any time.")
        }
        .alert("Reactivate \(firstName)?", isPresented: $showingActivateConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Reactivate") { activateEmployee() }
        } message: {
            Text("They will reappear on the active roster and can clock in with their badge.")
        }
        .alert("Delete Permanently?", isPresented: $showingDeleteConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) { deleteEmployee() }
        } message: {
            Text(deleteConfirmMessage)
        }
    }

    /// Built per-render so the message can name the employee and surface
    /// the card # that's about to free up — admins typically need the
    /// number to hand the physical card to a new hire on the spot.
    private var deleteConfirmMessage: String {
        guard let employee else { return "" }
        let name = employee.displayName
        let card: String = employee.hasAssignedCard
            ? "\nBadge #\(employee.rfidTag) will be released and can be given to someone else."
            : ""
        return "\(name)'s profile, photo, and entire punch history will be permanently deleted. This cannot be undone — use Deactivate if you may need their history later.\(card)"
    }

    // MARK: - Layouts

    private func landscapeLayout(_ employee: Employee, size: CGSize) -> some View {
        let leftWidth = min(470, max(400, size.width * 0.4))
        return HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(spacing: 16) {
                    regularProfileCard(for: employee, photoSize: 96)
                    classificationCard(for: employee)
                    actions(for: employee, twoAcross: true)
                }
                .padding(.leading, 24)
                .padding(.trailing, 12)
                .padding(.vertical, 20)
            }
            .frame(width: leftWidth)

            ScrollView {
                historySection(for: employee, compact: false)
                    .padding(.leading, 12)
                    .padding(.trailing, 24)
                    .padding(.vertical, 20)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func stackedLayout(_ employee: Employee, compact: Bool) -> some View {
        ScrollView {
            VStack(spacing: compact ? 16 : 20) {
                if compact {
                    compactProfileCard(for: employee)
                } else {
                    regularProfileCard(for: employee, photoSize: 120)
                }
                classificationCard(for: employee)
                actions(for: employee, twoAcross: !compact)
                historySection(for: employee, compact: compact)
            }
            .padding(compact ? 16 : 24)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
    }

    private var missingState: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 54, weight: .semibold))
                .foregroundStyle(Theme.textFaint)
                .accessibilityHidden(true)
            Text("This person is no longer on the roster")
                .font(.system(size: 22, weight: .black, design: .rounded))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            Text("They may have been deleted on this iPad or from the web portal.")
                .font(.system(size: 15, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .multilineTextAlignment(.center)
            Button {
                coordinator.go(to: .admin)
            } label: {
                Label("Back to \(backTitle)", systemImage: "chevron.left")
            }
            .buttonStyle(PrimaryButtonStyle())
            .frame(maxWidth: 360)
            .padding(.top, 8)
        }
        .padding(32)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                coordinator.go(to: .admin)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .bold))
                    Text(backTitle)
                }
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .padding(.trailing, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to \(backTitle)")

            Spacer(minLength: 8)

            if let employee {
                Text(employee.displayName)
                    .font(.system(size: 17, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }

            Spacer(minLength: 8)

            Button {
                AdminSessionState.shared.reset()
                coordinator.goHome()
            } label: {
                Label("Lock", systemImage: "lock.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .padding(.leading, 12)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Lock admin")
            .accessibilityHint("Returns to the time clock.")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(
            Theme.surface
                .shadow(color: Theme.tan.opacity(0.15), radius: 8, y: 2)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - Profile

    private func compactProfileCard(for employee: Employee) -> some View {
        VStack(spacing: 12) {
            profilePhoto(for: employee, size: 100)

            VStack(spacing: 4) {
                Text(employee.fullName)
                    .font(.system(size: 22, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                Text(employee.email)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if !employee.role.isEmpty {
                    Text(employee.role)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                }
                badgeLine(for: employee, size: 12)
                statusPills(for: employee)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .card()
    }

    private func regularProfileCard(for employee: Employee, photoSize: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 20) {
            profilePhoto(for: employee, size: photoSize)

            VStack(alignment: .leading, spacing: 6) {
                Text(employee.fullName)
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)
                Text(employee.email)
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if !employee.role.isEmpty {
                    Text(employee.role)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                        .accessibilityLabel("Job title: \(employee.role)")
                }
                badgeLine(for: employee, size: 13)
                statusPills(for: employee)
                    .padding(.top, 4)
            }

            Spacer(minLength: 0)
        }
        .card()
    }

    @ViewBuilder
    private func statusPills(for employee: Employee) -> some View {
        HStack(spacing: 8) {
            if employee.isActive {
                if employee.isCurrentlyClockedIn {
                    AdminStatusBadge(text: "CLOCKED IN", ink: Theme.success, fill: Theme.success.opacity(0.15))
                } else {
                    AdminStatusBadge(text: "CLOCKED OUT", ink: Theme.textMuted, fill: Theme.tan.opacity(0.2))
                }
            } else {
                AdminStatusBadge(text: "INACTIVE", ink: Theme.textMuted, fill: Theme.textFaint.opacity(0.15))
            }
        }
    }

    /// Badge number, or a plain-words "No badge assigned" instead of the
    /// internal `PENDING:<uuid>` placeholder.
    @ViewBuilder
    private func badgeLine(for employee: Employee, size: CGFloat) -> some View {
        if employee.hasAssignedCard {
            HStack(spacing: 8) {
                Image(systemName: "wave.3.right")
                    .accessibilityHidden(true)
                Text(employee.rfidTag)
                    .font(.system(size: size, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(Theme.textMuted)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Badge \(employee.rfidTag)")
        } else {
            HStack(spacing: 8) {
                Image(systemName: "wave.3.right")
                    .accessibilityHidden(true)
                Text("No badge assigned")
                    .font(.system(size: size, weight: .heavy, design: .rounded))
            }
            .foregroundStyle(Theme.goldInk)
        }
    }

    private func openBadgeStation() {
        coordinator.go(to: .badgeStation(focus: employeeID, returnTo: .employeeDetail(employeeID)))
    }

    private func profilePhoto(for employee: Employee, size: CGFloat) -> some View {
        EmployeeAvatar(employee: employee, size: size)
            .overlay(Circle().stroke(Theme.brandGradient, lineWidth: 3))
    }

    // MARK: - Classification

    /// Inline classification editor surfaced directly on the detail page so
    /// admins don't have to open the full Edit sheet (and re-confirm the
    /// PIN) just to change it. Saves on every selection change with a toast.
    private func classificationCard(for employee: Employee) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CLASSIFICATION")
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(2)
                .foregroundStyle(Theme.textMuted)
                .accessibilityAddTraits(.isHeader)

            Picker("Classification", selection: $profileRoleSelection) {
                ForEach(EmployeeRole.allCases) { role in
                    Text(role.displayName).tag(role)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .onChange(of: profileRoleSelection) { _, newValue in
                updateProfileRole(newValue)
            }

            Text("Which kind of shift they clock in for. “Both” asks at each clock-in.")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func updateProfileRole(_ newRole: EmployeeRole) {
        guard let employee else { return }
        guard employee.profileRole != newRole else { return }
        employee.profileRole = newRole
        employee.markDirty()
        do {
            try modelContext.save()
            Feedback.success()
            coordinator.showToast("Classification set to \(newRole.displayName).", style: .success)
            // Re-bind to force any computed views to re-render.
            self.employee = employee
        } catch {
            Feedback.error()
            coordinator.showToast("Couldn't save classification: \(error.localizedDescription)", style: .error)
            // Revert the picker so the UI mirrors what's actually persisted.
            profileRoleSelection = employee.profileRole
        }
    }

    // MARK: - Actions

    /// Everyday actions first (Edit, Badge); the destructive pair sits
    /// apart under "Account" with Deactivate — the safer choice — first.
    private func actions(for employee: Employee, twoAcross: Bool) -> some View {
        let layout = twoAcross
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            : AnyLayout(VStackLayout(spacing: 12))

        return VStack(alignment: .leading, spacing: 12) {
            layout {
                Button {
                    showingEdit = true
                } label: {
                    Label("Edit Profile", systemImage: "pencil")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(AdminActionButtonStyle(prominent: true))

                if employee.hasAssignedCard {
                    Button {
                        showingReplaceConfirm = true
                    } label: {
                        Label("Replace Lost Badge", systemImage: "creditcard.trianglebadge.exclamationmark")
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .buttonStyle(AdminActionButtonStyle())
                } else {
                    // Never had a badge: nothing was lost, so no fee prompt.
                    Button {
                        openBadgeStation()
                    } label: {
                        Label("Assign Badge", systemImage: "wave.3.right.circle.fill")
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .buttonStyle(AdminActionButtonStyle())
                }
            }

            Text("ACCOUNT")
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(2)
                .foregroundStyle(Theme.textMuted)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)

            layout {
                if employee.isActive {
                    Button(role: .destructive) {
                        showingDeactivateConfirm = true
                    } label: {
                        Label("Deactivate", systemImage: "person.fill.xmark")
                            .foregroundStyle(Theme.danger)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .buttonStyle(AdminActionButtonStyle())
                    .accessibilityLabel("Deactivate \(employee.displayName)")
                } else {
                    Button {
                        showingActivateConfirm = true
                    } label: {
                        Label("Reactivate", systemImage: "person.fill.checkmark")
                            .foregroundStyle(Theme.success)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .buttonStyle(AdminActionButtonStyle())
                    .accessibilityLabel("Reactivate \(employee.displayName)")
                }

                // Hard delete sits after Deactivate so it isn't the obvious
                // first choice. Use it when the badge needs to come back into
                // circulation for a new hire.
                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    Label("Delete Permanently", systemImage: "trash.fill")
                        .foregroundStyle(Theme.danger)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(AdminActionButtonStyle())
                .accessibilityLabel("Delete \(employee.displayName) permanently")
            }
        }
    }

    // MARK: - History

    private func historySection(for employee: Employee, compact: Bool) -> some View {
        let sorted = employee.punchLogs.sorted { $0.clockInTime > $1.clockInTime }
        let totalHours = sorted.compactMap { $0.totalHours }.reduce(0, +)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Punch History")
                        .font(.system(size: compact ? 18 : 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .accessibilityAddTraits(.isHeader)
                    Text(String(format: "%d punch%@ · %.1f hrs total", sorted.count, sorted.count == 1 ? "" : "es", totalHours))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                }
                Spacer(minLength: 8)

                Button {
                    showingAddPunch = true
                } label: {
                    Label("Add Punch", systemImage: "plus.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 14, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(Theme.gold))
                        .contentShape(Capsule())
                }
                .buttonStyle(AdminRowButtonStyle())
                .accessibilityHint("Record a punch for \(employee.displayName) by hand.")
            }

            if sorted.isEmpty {
                AdminEmptyState(
                    icon: "clock.badge.questionmark",
                    title: "No punches recorded",
                    message: "Their shifts appear here once they clock in, or add one by hand."
                )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(sorted) { log in
                        Button {
                            editingPunch = log
                        } label: {
                            punchRow(log, compact: compact)
                        }
                        .buttonStyle(AdminRowButtonStyle())
                    }
                }
            }
        }
        .card()
    }

    private func punchRow(_ log: PunchLog, compact: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(AdminDateFormat.weekdayDay.string(from: log.clockInTime))
                        .font(.system(size: compact ? 13 : 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    ShiftRolePill(role: log.shiftRole)
                }
                HStack(spacing: 6) {
                    Text("IN \(AdminDateFormat.time.string(from: log.clockInTime))")
                    Text("·")
                    if let out = log.clockOutTime {
                        Text("OUT \(AdminDateFormat.time.string(from: out))")
                    } else {
                        Text("STILL OPEN")
                            .foregroundStyle(Theme.goldInk)
                    }
                }
                .font(.system(size: compact ? 12 : 13, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 4) {
                Text(log.totalHours.map { String(format: "%.2f h", $0) } ?? "—")
                    .font(.system(size: compact ? 14 : 15, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
                if log.wasForcedOut {
                    AdminStatusBadge(text: "FORCED", ink: Theme.goldInk, fill: Theme.gold.opacity(0.25))
                }
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.textFaint)
                .padding(.leading, 4)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 10 : 12)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.cream.opacity(0.7))
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the punch editor.")
    }

    // MARK: - Mutations

    private func deactivateEmployee() {
        guard let employee else { return }
        // If they're on the clock when deactivated, close the open shift
        // so it doesn't sit dangling in payroll exports forever.
        if employee.isCurrentlyClockedIn,
           let open = employee.punchLogs.filter(\.isOpen).max(by: { $0.clockInTime < $1.clockInTime }) {
            open.clockOutTime = .now
            open.wasForcedOut = true
            open.markDirty()
            employee.isCurrentlyClockedIn = false
        }
        employee.isActive = false
        employee.markDirty()
        try? modelContext.save()
        Feedback.success()
        coordinator.showToast("\(employee.displayName) deactivated.", style: .success)
        // Re-bind the local state so the UI flips to "Reactivate" without
        // a navigation pop. The @Model object is the same instance.
        self.employee = employee
    }

    private func activateEmployee() {
        guard let employee else { return }
        employee.isActive = true
        employee.markDirty()
        try? modelContext.save()
        Feedback.success()
        coordinator.showToast("\(employee.displayName) reactivated.", style: .success)
        self.employee = employee
    }

    /// Hard delete — wipes the employee row, their photo file, and (via
    /// the cascade rule on `Employee.punchLogs`) every punch attached to
    /// them. Once the row is gone the unique-constraint slot on `rfidTag`
    /// is freed, so the card can be re-registered to a new person on the
    /// next scan.
    private func deleteEmployee() {
        guard let employee else { return }

        let displayName = employee.displayName
        let photoFileName = employee.photoFileName

        // Queue the cloud tombstones *before* the rows vanish — afterwards
        // there is nothing left to mark dirty and the deletion would be
        // invisible to Supabase. The punches need their own entries: the
        // server's FK cascade only fires on a hard delete, and setting
        // `deleted_at` on the employee doesn't propagate.
        SyncDeletionQueue.enqueueEmployee(employee, in: modelContext)

        // Drop the model first so the cascade fires; SwiftData removes
        // the related PunchLog rows in the same save.
        modelContext.delete(employee)

        do {
            try modelContext.save()
        } catch {
            Feedback.error()
            coordinator.showToast("Couldn't delete: \(error.localizedDescription)", style: .error)
            return
        }

        // Photo cleanup runs after the save so we don't orphan the file
        // on disk if SwiftData rolls the delete back. Best-effort — the
        // PhotoStorage helper already swallows IO errors.
        if !photoFileName.isEmpty {
            PhotoStorage.delete(fileName: photoFileName)
        }

        Feedback.success()
        coordinator.showToast("\(displayName) deleted.", style: .success)
        // Pop back to the roster so we don't render stale fields against
        // a now-deleted model object.
        coordinator.go(to: .admin)
    }
}
