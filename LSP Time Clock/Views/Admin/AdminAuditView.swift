import SwiftUI
import SwiftData
import Combine

/// Audit / housekeeping section. Surfaces shifts that are still open
/// past the 12-hour threshold (probable forgotten clock-outs), and lets
/// the admin add a missing punch retroactively for an employee who
/// forgot their card.
///
/// Layout: in landscape the two lists sit side by side so both are above
/// the fold; in portrait they stack. Punch edits open as a sheet (never a
/// push — `PunchLogEditView` has its own navigation bar and Save/Cancel).
struct AdminAuditView: View {
    @Environment(AppCoordinator.self) private var coordinator

    /// Only open shifts matter here; filtering in the store keeps this
    /// cheap however long the punch history gets.
    @Query(
        filter: #Predicate<PunchLog> { $0.clockOutTime == nil },
        sort: [SortDescriptor(\PunchLog.clockInTime, order: .reverse)]
    )
    private var openLogs: [PunchLog]

    @State private var now: Date = .now
    private let ticker = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    @State private var showingManualAdd = false
    @State private var editing: PunchLog?
    @State private var pendingForceOutID: UUID?

    private var missedPunches: [PunchLog] {
        MissedPunches.missed(in: openLogs, now: now)
    }

    private var openShifts: [PunchLog] {
        openLogs.filter { !MissedPunches.isMissed($0, now: now) }
    }

    var body: some View {
        let missed = missedPunches
        let open = openShifts

        LayoutModeReader { mode, _ in
            ScrollView {
                Group {
                    if mode.isLandscape {
                        HStack(alignment: .top, spacing: 20) {
                            missedCard(missed).frame(maxWidth: .infinity)
                            openShiftsCard(open).frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 20) {
                            missedCard(missed)
                            openShiftsCard(open)
                        }
                    }
                }
                .padding(mode.isCompact ? 16 : 24)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle("Audit")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingManualAdd = true
                } label: {
                    Label("Add Punch", systemImage: "plus.circle.fill")
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityHint("Record a punch for someone who forgot their badge.")
            }
        }
        .onReceive(ticker) { now = $0 }
        .onAppear { now = .now }
        .sheet(isPresented: $showingManualAdd) {
            ManualPunchAddView()
        }
        .sheet(item: $editing) { log in
            PunchLogEditView(log: log)
        }
    }

    // MARK: - Cards

    private func missedCard(_ missed: [PunchLog]) -> some View {
        DashboardCard(
            "Missed Punches (over 12 h)",
            trailing: AnyView(
                Text("\(missed.count)")
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .foregroundStyle(missed.isEmpty ? Theme.textMuted : Theme.goldInk)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(missed.isEmpty ? Theme.tan.opacity(0.15) : Theme.warning.opacity(0.22)))
                    .accessibilityLabel("\(missed.count) missed")
            )
        ) {
            if missed.isEmpty {
                AdminEmptyState(
                    icon: "checkmark.seal.fill",
                    title: "No missed punches",
                    message: "Shifts still open 12 hours after clock-in show up here.",
                    iconTint: Theme.success
                )
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(missed) { log in
                        MissedPunchRow(
                            log: log,
                            now: now,
                            pendingID: $pendingForceOutID,
                            onEdit: { editing = $0 }
                        )
                    }
                }
            }
        }
    }

    private func openShiftsCard(_ open: [PunchLog]) -> some View {
        DashboardCard("Open Shifts (under 12 h)") {
            if open.isEmpty {
                AdminEmptyState(
                    icon: "clock",
                    title: "No other open shifts",
                    message: "Anyone clocked in right now will be listed here."
                )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(open) { log in
                        Button {
                            editing = log
                        } label: {
                            openRow(log)
                        }
                        .buttonStyle(AdminRowButtonStyle())
                    }
                }
            }
        }
    }

    private func openRow(_ log: PunchLog) -> some View {
        let elapsed = now.timeIntervalSince(log.clockInTime)

        return HStack(spacing: 12) {
            if let emp = log.employee {
                EmployeeAvatar(employee: emp, size: 36)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(log.employee?.displayName ?? "Unknown")
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                Text("In since \(AdminDateFormat.time.string(from: log.clockInTime)) · \(DurationFormat.short(elapsed))")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textMuted)
            }
            Spacer(minLength: 8)
            Image(systemName: "pencil")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Theme.textMuted)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.surfaceSubtle)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the punch editor.")
    }
}

/// Sheet for retroactively recording a punch on behalf of a staff member
/// who forgot their card. When `prefilledEmployee` is non-nil the picker
/// is hidden and the punch is locked to that employee — used by the
/// detail view's "Add Punch" affordance.
struct ManualPunchAddView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(AppCoordinator.self) private var coordinator

    @Query(sort: [SortDescriptor(\Employee.firstName), SortDescriptor(\Employee.lastName)])
    private var employees: [Employee]

    var prefilledEmployee: Employee? = nil

    @State private var selectedEmployeeID: UUID?
    @State private var clockIn: Date = Calendar.current.date(byAdding: .hour, value: -1, to: .now) ?? .now
    @State private var hasClockOut: Bool = true
    @State private var clockOut: Date = .now
    @State private var saveError: String?

    private var eligible: [Employee] {
        if let prefilledEmployee {
            return [prefilledEmployee]
        }
        return employees.filter { $0.isActive && $0.hasAssignedCard }
    }

    private var canSave: Bool {
        guard let id = selectedEmployeeID,
              eligible.contains(where: { $0.id == id }) else { return false }
        if hasClockOut { return clockOut > clockIn }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                if let prefilledEmployee {
                    Section {
                        HStack(spacing: 12) {
                            EmployeeAvatar(employee: prefilledEmployee, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(prefilledEmployee.displayName)
                                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                                Text(prefilledEmployee.profileRole.displayName)
                                    .font(.system(size: 12, weight: .medium, design: .rounded))
                                    .foregroundStyle(Theme.textMuted)
                            }
                        }
                    }
                } else {
                    Section {
                        Picker("Staff member", selection: $selectedEmployeeID) {
                            Text("Select…").tag(UUID?.none)
                            ForEach(eligible) { emp in
                                Text(emp.displayName).tag(Optional(emp.id))
                            }
                        }
                    } header: {
                        Text("Staff member")
                    } footer: {
                        Text("Only active staff with a badge are listed.")
                    }
                }

                Section {
                    DatePicker("Clock in", selection: $clockIn)
                    Toggle("Add clock out", isOn: $hasClockOut)
                    if hasClockOut {
                        DatePicker("Clock out", selection: $clockOut, in: clockIn...)
                    }
                } header: {
                    Text("Times")
                } footer: {
                    if hasClockOut, clockOut > clockIn {
                        Text("Shift length: \(DurationFormat.short(clockOut.timeIntervalSince(clockIn)))")
                    } else if !hasClockOut {
                        Text("Without a clock-out the shift stays open and they show as clocked in.")
                    }
                }

                if let saveError {
                    Section {
                        Text(saveError)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.danger)
                    }
                }
            }
            .navigationTitle("Add Punch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { commit() }
                        .disabled(!canSave)
                }
            }
            .tint(Theme.goldInk)
            .onAppear {
                if let prefilledEmployee, selectedEmployeeID == nil {
                    selectedEmployeeID = prefilledEmployee.id
                }
            }
        }
    }

    private func commit() {
        guard let id = selectedEmployeeID,
              let employee = eligible.first(where: { $0.id == id }) else { return }

        let log = PunchLog(
            employee: employee,
            clockInTime: clockIn,
            clockOutTime: hasClockOut ? clockOut : nil
        )
        modelContext.insert(log)
        log.markDirty()
        // isCurrentlyClockedIn is local-only bookkeeping (no server column) —
        // marking the employee dirty for it would push a full stale row and
        // could revert a fresher portal edit.
        if !hasClockOut {
            employee.isCurrentlyClockedIn = true
        }

        do {
            try modelContext.save()
            Feedback.success()
            coordinator.showToast("Punch added for \(employee.displayName).", style: .success)
            dismiss()
        } catch {
            saveError = error.localizedDescription
            Feedback.error()
        }
    }
}
