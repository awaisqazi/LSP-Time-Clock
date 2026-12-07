import SwiftUI
import SwiftData

/// The coordinators' checklist on the welcome screen: today's progress and
/// the next few open tasks. Read only; tapping it opens today's full list
/// (`ShiftTasksChecklistOverlay`, which has the QR code). No QR code here:
/// instructors see this screen too and must not think they need to scan
/// anything. Never an error: without a usable plan it simply says to tick
/// tasks on the phone.
///
/// `IdleView` drops one of these in at each place it could go; each renders
/// only where its `placement` suits the current theme and layout:
/// * Mural Park (photo), landscape and portrait: on the photo, at the top.
/// * Classic, landscape: on the brand panel, under the logo.
/// * Classic, portrait: in the action panel, above the button.
/// * Compact: one short row.
struct ShiftTasksIdlePanel: View {
    enum Placement {
        /// Overlaid on the brand panel (landscape, or portrait with a photo).
        case brandPanel
        /// Inside the action panel (Classic portrait).
        case actionPanel
        /// The single column (compact).
        case compact
    }

    @Environment(SyncEngine.self) private var syncEngine
    @Environment(\.kioskTheme) private var theme
    @Environment(\.layoutMode) private var layoutMode

    /// The same messages, and the same filter, as the welcome screen's
    /// announcement banner: when it shows, the action panel lists fewer
    /// tasks so the button keeps its room.
    @Query(sort: [SortDescriptor(\KioskMessage.sortOrder)])
    private var cachedMessages: [KioskMessage]

    /// Sign-offs saved on this iPad, laid over the plan so a tick shows as
    /// done before the server knows (`ShiftTasks.overlay`).
    @Query(sort: [SortDescriptor(\ShiftSignoff.signedAt)])
    private var localSignoffs: [ShiftSignoff]

    private var plan: ShiftPlan? { ShiftTasks.overlay(syncEngine.shiftPlan, signoffs: localSignoffs) }

    let placement: Placement
    @Binding var showsList: Bool

    /// The idle backstop refresh. The engine's own idle poll usually pulls
    /// the plan first; `refreshShiftPlanIfStale` skips when it has.
    static let refreshInterval: TimeInterval = 180
    static let refreshTimeout: TimeInterval = 4
    /// The status bar height, for the photo layouts that run under it.
    private static let statusBarInset: CGFloat = 24
    /// Space between the panel's edge and its content, on every placement.
    private static let inset: CGFloat = 16

    private var hasHero: Bool { theme.assets.heroImage != nil }

    private var applies: Bool {
        switch placement {
        case .brandPanel: layoutMode == .landscape || (layoutMode == .portrait && hasHero)
        case .actionPanel: layoutMode == .portrait && !hasHero
        case .compact: layoutMode == .compact
        }
    }

    var body: some View {
        if applies {
            positioned
                .task {
                    await syncEngine.refreshShiftPlanIfStale(olderThan: Self.refreshInterval - 10, timeout: Self.refreshTimeout)
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(Self.refreshInterval))
                        if Task.isCancelled { return }
                        await syncEngine.refreshShiftPlanIfStale(olderThan: Self.refreshInterval - 10, timeout: Self.refreshTimeout)
                    }
                }
        }
    }

    // MARK: - Placement

    @ViewBuilder
    private var positioned: some View {
        switch placement {
        case .brandPanel where hasHero:
            // On the photo's plain sky, clear of the status bar; the hero
            // copy at the bottom stays uncovered.
            let isLandscape = layoutMode == .landscape
            panel(taskLimit: { _ in isLandscape ? 3 : 2 })
                .padding(.top, Self.statusBarInset + (isLandscape ? 16 : 10))
                .padding(.horizontal, isLandscape ? 32 : 56)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .brandPanel:
            panel(taskLimit: { _ in 3 })
                .padding(.horizontal, 40)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        case .actionPanel:
            // Shares the column with the announcements: two tasks while
            // any are showing, so the "Clock in / out" button keeps its room.
            panel(taskLimit: { date in hasAnnouncements(on: date) ? 2 : 3 })
                .frame(maxWidth: 560)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        case .compact:
            compactRow
                .frame(maxWidth: 560)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
    }

    // MARK: - Panel

    /// `taskLimit` is read on each minute tick, with that tick's date.
    private func panel(taskLimit: @escaping (Date) -> Int) -> some View {
        TimelineView(.everyMinute) { context in
            let overview = ShiftTasksOverview.usable(plan, now: context.date)
            Button(action: open) {
                VStack(alignment: .leading, spacing: 5) {
                    title(size: 19)
                    if let overview {
                        Text(progressLine(overview, now: context.date))
                            .font(theme.type.body(15, weight: .semibold))
                            .foregroundStyle(theme.palette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        nextOpen(overview, limit: taskLimit(context.date))
                        tapHint
                            .padding(.top, 2)
                    } else {
                        fallbackLine(size: 15)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(ShiftTasksPanelBackground(padding: Self.inset))
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(overview, now: context.date))
            .accessibilityHint("Opens today's full list")
            .accessibilityAddTraits(.isButton)
        }
    }

    private var compactRow: some View {
        TimelineView(.everyMinute) { context in
            let overview = ShiftTasksOverview.usable(plan, now: context.date)
            Button(action: open) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        title(size: 15)
                        if let overview {
                            Text(progressLine(overview, now: context.date))
                                .font(theme.type.body(13, weight: .semibold))
                                .foregroundStyle(theme.palette.textMuted)
                                .lineLimit(2)
                                .minimumScaleFactor(0.8)
                        } else {
                            fallbackLine(size: 13)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if overview != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(theme.palette.accentText)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 44)
                .modifier(ShiftTasksPanelBackground(padding: Self.inset, cornerRadius: 18))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(overview, now: context.date))
            .accessibilityHint("Opens today's full list")
            .accessibilityAddTraits(.isButton)
        }
    }

    // MARK: - Pieces

    private func title(size: CGFloat) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checklist")
                .font(.system(size: size - 2, weight: .bold))
                .foregroundStyle(theme.palette.accentText)
                .accessibilityHidden(true)
            Text("Coordinator checklist")
                .font(theme.type.title(size))
                .foregroundStyle(theme.palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func fallbackLine(size: CGFloat) -> some View {
        Text("Tick your tasks on your phone")
            .font(theme.type.body(size, weight: .semibold))
            .foregroundStyle(theme.palette.textMuted)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func nextOpen(_ overview: ShiftTasksOverview, limit: Int) -> some View {
        let p = theme.palette
        let rows = overview.nextOpen(limit: limit)
        if rows.isEmpty {
            Text("Everything is ticked off today.")
                .font(theme.type.body(15, weight: .semibold))
                .foregroundStyle(p.successText)
                .lineLimit(1)
        } else {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Image(systemName: "circle")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(p.checkOff)
                    Text(row.task.text)
                        .font(theme.type.body(15))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let time = ShiftTasks.displayTime(row.task.time) {
                        Text(time)
                            .font(theme.type.body(14, weight: .semibold))
                            .foregroundStyle(p.accentText)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }
        }
    }

    /// "3 of 10 done today", plus " · as of 9:41 AM" once the plan is more
    /// than 15 minutes old.
    private func progressLine(_ overview: ShiftTasksOverview, now: Date) -> String {
        guard let plan = syncEngine.shiftPlan else { return overview.progressLine }
        return ShiftTasks.withFreshness(overview.progressLine, fetchedAt: plan.fetchedAt, now: now) {
            KioskFormatters.shortTime.string(from: $0)
        }
    }

    private func hasAnnouncements(on date: Date) -> Bool {
        cachedMessages.contains { $0.isStudioWide(on: date) }
    }

    private var tapHint: some View {
        HStack(spacing: 4) {
            Text("Tap to see the full list")
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .bold))
        }
        .font(theme.type.body(13, weight: .semibold))
        .foregroundStyle(theme.palette.accentText)
        .lineLimit(1)
    }

    private func accessibilityLabel(_ overview: ShiftTasksOverview?, now: Date) -> String {
        if let overview {
            return "Coordinator checklist, \(progressLine(overview, now: now))"
        }
        return "Coordinator checklist, tick your tasks on your phone"
    }

    private func open() {
        Feedback.tap()
        showsList = true
    }
}
