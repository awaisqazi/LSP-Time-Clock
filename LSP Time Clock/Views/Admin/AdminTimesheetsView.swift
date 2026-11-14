import SwiftUI
import SwiftData

/// Date-range timesheet exports + a live preview of the punches that
/// would be exported. Tapping a row opens the manual-edit sheet.
struct AdminTimesheetsView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @Query(sort: [SortDescriptor(\PunchLog.clockInTime, order: .reverse)])
    private var allLogs: [PunchLog]

    @State private var startDate: Date = Self.defaultStart()
    @State private var endDate: Date = Self.defaultEnd()
    @State private var exportURL: URL?
    @State private var backupURL: URL?
    @State private var editing: PunchLog?

    private var isCompact: Bool { hSizeClass == .compact }

    /// Logs whose clock-in falls in the chosen range, newest first.
    private var rangeLogs: [PunchLog] {
        let range = startOfDay(startDate)...endOfDay(endDate)
        return allLogs.filter { range.contains($0.clockInTime) }
    }

    private var totalHours: Double {
        rangeLogs.compactMap(\.totalHours).reduce(0, +)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                rangeCard
                summaryRow
                logsCard
            }
            .padding(isCompact ? 16 : 24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle("Timesheets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                // Every state has a visible row: the menu used to open
                // empty until both CSV files had been written.
                Menu {
                    Section("Selected range · \(rangeLabel)") {
                        if let url = exportURL {
                            ShareLink(item: url, preview: SharePreview(
                                "Timesheet \(rangeLabel)",
                                icon: Image(systemName: "doc.text")
                            )) {
                                Label(
                                    rangeLogs.isEmpty
                                        ? "Timesheet (no punches — headers only)"
                                        : "Timesheet (\(rangeLogs.count) shift\(rangeLogs.count == 1 ? "" : "s"))",
                                    systemImage: "calendar"
                                )
                            }
                        } else {
                            Label("Preparing timesheet…", systemImage: "hourglass")
                                .foregroundStyle(Theme.textMuted)
                        }
                    }
                    Section("Everything") {
                        if let url = backupURL {
                            ShareLink(item: url, preview: SharePreview(
                                "LSP Full Backup",
                                icon: Image(systemName: "externaldrive.badge.timemachine")
                            )) {
                                Label(
                                    allLogs.isEmpty ? "Full Backup (no punches yet)" : "Full Backup (all history)",
                                    systemImage: "externaldrive.badge.timemachine"
                                )
                            }
                        } else {
                            Label("Preparing full backup…", systemImage: "hourglass")
                                .foregroundStyle(Theme.textMuted)
                        }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityHint("Share the timesheet or a full backup as CSV.")
            }
        }
        .task(id: cacheKey) {
            exportURL = makeURL()
        }
        .task(id: backupCacheKey) {
            backupURL = makeBackupURL()
        }
        .sheet(item: $editing) { log in
            PunchLogEditView(log: log)
        }
        .onChange(of: startDate) { _, newStart in
            if endDate < newStart { endDate = newStart }
        }
    }

    // MARK: - Sections

    private var rangeCard: some View {
        DashboardCard("Date Range") {
            VStack(alignment: .leading, spacing: 14) {
                if isCompact {
                    DatePicker("Start", selection: $startDate, displayedComponents: .date)
                    DatePicker("End", selection: $endDate, in: startDate..., displayedComponents: .date)
                } else {
                    HStack(spacing: 24) {
                        DatePicker("Start", selection: $startDate, displayedComponents: .date)
                        DatePicker("End", selection: $endDate, in: startDate..., displayedComponents: .date)
                    }
                }

                // Wraps to a second line rather than squeezing on narrow
                // widths; each chip is a full 44 pt tall.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { quickRangeChips }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8)], spacing: 8) {
                        quickRangeChips
                    }
                }
            }
            .tint(Theme.goldInk)
        }
    }

    @ViewBuilder
    private var quickRangeChips: some View {
        ForEach(QuickRange.allCases) { range in
            quickRangeButton(range)
        }
    }

    private enum QuickRange: String, CaseIterable, Identifiable {
        case thisWeek = "This Week"
        case lastWeek = "Last Week"
        case thisMonth = "This Month"
        case last30 = "Last 30 Days"
        var id: String { rawValue }

        /// (start, end) for this preset, relative to `now`.
        func interval(now: Date = .now) -> (Date, Date) {
            let cal = Calendar.current
            switch self {
            case .thisWeek:
                let i = cal.dateInterval(of: .weekOfYear, for: now)
                return (i?.start ?? now, i.map { $0.end.addingTimeInterval(-1) } ?? now)
            case .lastWeek:
                let i = cal.dateInterval(of: .weekOfYear, for: now)
                let start = i.flatMap { cal.date(byAdding: .day, value: -7, to: $0.start) } ?? now
                let end = i.flatMap { cal.date(byAdding: .day, value: -7, to: $0.end.addingTimeInterval(-1)) } ?? now
                return (start, end)
            case .thisMonth:
                let i = cal.dateInterval(of: .month, for: now)
                return (i?.start ?? now, i.map { $0.end.addingTimeInterval(-1) } ?? now)
            case .last30:
                return (cal.date(byAdding: .day, value: -30, to: now) ?? now, now)
            }
        }
    }

    /// The preset matching the current pickers (compared by calendar day),
    /// so the active chip can be highlighted.
    private var activeQuickRange: QuickRange? {
        let cal = Calendar.current
        return QuickRange.allCases.first { range in
            let (s, e) = range.interval()
            return cal.isDate(s, inSameDayAs: startDate) && cal.isDate(e, inSameDayAs: endDate)
        }
    }

    private func quickRangeButton(_ range: QuickRange) -> some View {
        let selected = activeQuickRange == range
        return Button {
            let (s, e) = range.interval()
            startDate = s
            endDate = e
            Feedback.tap()
        } label: {
            Text(range.rawValue)
                .font(.system(size: 14, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    Capsule()
                        .fill(selected ? Theme.gold : Theme.tan.opacity(0.18))
                        .overlay(Capsule().stroke(selected ? Theme.gold : Color.clear, lineWidth: 1))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(AdminRowButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var summaryRow: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 140), spacing: 16)],
            spacing: 16
        ) {
            MetricTile(
                title: "Shifts",
                value: "\(rangeLogs.count)",
                icon: "wave.3.right",
                tint: Theme.goldInk
            )
            MetricTile(
                title: "Total Hours",
                value: String(format: "%.2f", totalHours),
                icon: "clock.fill",
                tint: Theme.success
            )
            MetricTile(
                title: "Open Shifts",
                value: "\(rangeLogs.filter(\.isOpen).count)",
                icon: "exclamationmark.triangle.fill",
                tint: Theme.goldInk
            )
        }
    }

    private var logsCard: some View {
        DashboardCard("Recent Punches in Range") {
            if rangeLogs.isEmpty {
                AdminEmptyState(
                    icon: "calendar.badge.exclamationmark",
                    title: "No punches in this range",
                    message: "Pick another range above, or add a missed punch from Audit."
                )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(rangeLogs.prefix(50)) { log in
                        Button {
                            editing = log
                        } label: {
                            logRow(log)
                        }
                        .buttonStyle(AdminRowButtonStyle())
                    }
                    if rangeLogs.count > 50 {
                        Text("Showing 50 of \(rangeLogs.count). Export the CSV for the full list.")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 6)
                    }
                }
            }
        }
    }

    private func logRow(_ log: PunchLog) -> some View {
        HStack(spacing: 14) {
            Text(AdminDateFormat.monthDay.string(from: log.clockInTime).uppercased())
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(1.2)
                .foregroundStyle(Theme.textMuted)
                .multilineTextAlignment(.center)
                .frame(width: 56)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(log.employee?.displayName ?? "Unknown")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .layoutPriority(1)
                    ShiftRolePill(role: log.shiftRole)
                }
                HStack(spacing: 6) {
                    Text("IN \(AdminDateFormat.time.string(from: log.clockInTime))")
                    Text("·")
                    if let out = log.clockOutTime {
                        Text("OUT \(AdminDateFormat.time.string(from: out))")
                    } else {
                        Text("STILL OPEN").foregroundStyle(Theme.goldInk)
                    }
                }
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1)
            }

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 4) {
                Text(log.totalHours.map { String(format: "%.2fh", $0) } ?? "—")
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
                if log.wasForcedOut {
                    AdminStatusBadge(text: "FORCED", ink: Theme.goldInk, fill: Theme.gold.opacity(0.25))
                }
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.textFaint)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.surfaceSubtle)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the punch editor.")
    }

    // MARK: - Helpers

    private var rangeLabel: String {
        "\(AdminDateFormat.isoDay.string(from: startDate)) to \(AdminDateFormat.isoDay.string(from: endDate))"
    }

    /// Cache key invalidates when range *or* underlying logs change. We
    /// hash log IDs and last-modified-ish properties so manual edits to a
    /// row invalidate the export.
    private var cacheKey: Int {
        var hasher = Hasher()
        hasher.combine(startDate.timeIntervalSince1970)
        hasher.combine(endDate.timeIntervalSince1970)
        for log in rangeLogs {
            hasher.combine(log.id)
            hasher.combine(log.clockInTime)
            hasher.combine(log.clockOutTime)
        }
        return hasher.finalize()
    }

    /// Invalidates on any change to any punch, not just the ones in the
    /// visible range — a full backup that silently omits last month's
    /// correction would be worse than no backup at all.
    private var backupCacheKey: Int {
        var hasher = Hasher()
        for log in allLogs {
            hasher.combine(log.id)
            hasher.combine(log.clockInTime)
            hasher.combine(log.clockOutTime)
            hasher.combine(log.updatedAt)
        }
        return hasher.finalize()
    }

    private func makeBackupURL() -> URL? {
        let csv = CSVExporter.csv(from: allLogs)
        return try? CSVExporter.writeToTempFile(
            csv,
            fileName: "LSP-Full-Backup-\(AdminDateFormat.fileStamp.string(from: Date())).csv"
        )
    }

    private func makeURL() -> URL? {
        let csv = CSVExporter.timesheetCSV(
            allLogs,
            from: startOfDay(startDate),
            to: endOfDay(endDate)
        )
        let f = AdminDateFormat.compactDay
        let name = "LSP-Timesheets-\(f.string(from: startDate))-to-\(f.string(from: endDate)).csv"
        return try? CSVExporter.writeToTempFile(csv, fileName: name)
    }

    private func startOfDay(_ date: Date) -> Date {
        Calendar.current.startOfDay(for: date)
    }

    private func endOfDay(_ date: Date) -> Date {
        let cal = Calendar.current
        let next = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: date)) ?? date
        return next.addingTimeInterval(-1)
    }

    private static func defaultStart() -> Date {
        Calendar.current.dateInterval(of: .weekOfYear, for: .now)?.start ?? .now
    }

    private static func defaultEnd() -> Date { .now }
}
