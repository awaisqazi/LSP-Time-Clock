import SwiftUI
import SwiftData
import Combine

/// Overview / "at-a-glance" dashboard. The first thing an admin sees when
/// they unlock the kiosk: who's on the clock, how many hours have been
/// tracked this week, and which shifts look forgotten.
///
/// Layout: the four metrics sit in one row in both iPad orientations. In
/// landscape the clocked-in tiles and the missed-punch list sit side by side
/// (when there are missed punches) so both are above the fold; in portrait
/// they stack.
struct AdminOverviewView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext

    @Query private var employees: [Employee]
    @Query private var allLogs: [PunchLog]

    /// Caller hook so the overview can deep-link into another sidebar
    /// section (e.g. "See all 4 missed punches" → audit tab).
    var switchTo: (AdminSection) -> Void

    @State private var now: Date = .now
    @State private var pendingForceOutID: UUID?
    private let ticker = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var activeEmployees: [Employee] { employees.filter { $0.isActive } }

    private var clockedIn: [(employee: Employee, shift: PunchLog?)] {
        activeEmployees
            .filter { $0.isCurrentlyClockedIn }
            .map { ($0, openShift(for: $0)) }
            .sorted { ($0.shift?.clockInTime ?? .distantFuture) < ($1.shift?.clockInTime ?? .distantFuture) }
    }

    private var hoursThisWeek: Double {
        let cal = Calendar.current
        let weekStart = cal.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        return allLogs
            .filter { $0.clockInTime >= weekStart }
            .compactMap { $0.totalHours }
            .reduce(0, +)
    }

    private var punchesToday: Int {
        let cal = Calendar.current
        return allLogs.reduce(0) { acc, log in
            var add = 0
            if cal.isDateInToday(log.clockInTime) { add += 1 }
            if let out = log.clockOutTime, cal.isDateInToday(out) { add += 1 }
            return acc + add
        }
    }

    private var missedPunches: [PunchLog] {
        MissedPunches.missed(in: allLogs, now: now)
    }

    var body: some View {
        let clockedIn = self.clockedIn
        let missed = missedPunches

        LayoutModeReader { mode, _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    metricsGrid(onSite: clockedIn.count, compact: mode.isCompact)

                    if mode.isLandscape && !missed.isEmpty {
                        HStack(alignment: .top, spacing: 20) {
                            clockedInCard(clockedIn, minTile: 220)
                                .frame(maxWidth: .infinity)
                            missedPunchesCard(missed)
                                .frame(maxWidth: .infinity)
                        }
                    } else {
                        clockedInCard(clockedIn, minTile: 250)
                        if !missed.isEmpty {
                            missedPunchesCard(missed)
                        }
                    }
                }
                .padding(mode.isCompact ? 16 : 24)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle("Overview")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(ticker) { now = $0 }
        .onAppear { now = .now }
    }

    // MARK: - Sections

    private func metricsGrid(onSite: Int, compact: Bool) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: compact ? 150 : 170), spacing: 16)],
            spacing: 16
        ) {
            MetricTile(
                title: "Currently On-Site",
                value: "\(onSite)",
                icon: "person.fill.checkmark",
                tint: Theme.success
            )
            MetricTile(
                title: "Hours This Week",
                value: String(format: "%.1f", hoursThisWeek),
                icon: "clock.fill",
                tint: Theme.goldInk
            )
            MetricTile(
                title: "Punches Today",
                value: "\(punchesToday)",
                icon: "wave.3.right",
                tint: Theme.textMuted
            )
            MetricTile(
                title: "Active Roster",
                value: "\(activeEmployees.count)",
                icon: "person.2.fill",
                tint: Theme.text
            )
        }
    }

    private func clockedInCard(_ list: [(employee: Employee, shift: PunchLog?)], minTile: CGFloat) -> some View {
        DashboardCard("Currently Clocked In") {
            if list.isEmpty {
                AdminEmptyState(
                    icon: "moon.zzz.fill",
                    title: "Nobody is clocked in",
                    message: "People appear here as soon as they clock in."
                )
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: minTile), spacing: 12, alignment: .top)],
                    spacing: 12
                ) {
                    ForEach(list, id: \.employee.id) { item in
                        Button {
                            coordinator.go(to: .adminEmployeeDetail(employeeID: item.employee.id))
                        } label: {
                            clockedInTile(item.employee, shift: item.shift)
                        }
                        .buttonStyle(AdminRowButtonStyle())
                    }
                }
            }
        }
    }

    /// Name gets its own line (up to two), the shift-role pill sits on the
    /// line below with the elapsed time, so long names no longer truncate
    /// to "Rosa Figu…" and the pill never wraps.
    private func clockedInTile(_ employee: Employee, shift: PunchLog?) -> some View {
        let elapsed = shift.map { now.timeIntervalSince($0.clockInTime) } ?? 0

        return HStack(alignment: .center, spacing: 12) {
            EmployeeAvatar(employee: employee, size: 44)
            VStack(alignment: .leading, spacing: 5) {
                Text(employee.displayName)
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if !employee.role.isEmpty {
                    Text(employee.role)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    if let shift {
                        ShiftRolePill(role: shift.shiftRole)
                    }
                    // Muted ink, not success green: green 12 pt text on the
                    // tile's off-white is under 4.5:1.
                    Label(DurationFormat.short(elapsed), systemImage: "clock")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.textFaint)
                .accessibilityHidden(true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.surfaceSubtle)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Theme.surfaceStroke, lineWidth: 1)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(employee.displayName), \(shift?.shiftRole.displayName ?? "") shift, on the clock \(DurationFormat.short(elapsed))")
        .accessibilityHint("Opens their profile.")
    }

    private func missedPunchesCard(_ missed: [PunchLog]) -> some View {
        DashboardCard(
            "Missed Punches",
            trailing: AnyView(
                Button {
                    switchTo(.audit)
                } label: {
                    Text(missed.count > 3 ? "See all \(missed.count)" : "Open Audit")
                        .font(.system(size: 14, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.goldInk)
                        .padding(.horizontal, 4)
                        .adminHitTarget()
                }
                .buttonStyle(AdminRowButtonStyle())
            )
        ) {
            VStack(spacing: 10) {
                ForEach(missed.prefix(3)) { log in
                    MissedPunchRow(log: log, now: now, pendingID: $pendingForceOutID)
                }
                if missed.count > 3 {
                    Text("+ \(missed.count - 3) more in Audit")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Helpers

    private func openShift(for employee: Employee) -> PunchLog? {
        employee.punchLogs
            .filter(\.isOpen)
            .max(by: { $0.clockInTime < $1.clockInTime })
    }
}
