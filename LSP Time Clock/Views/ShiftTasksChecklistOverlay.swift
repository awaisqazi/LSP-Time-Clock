import SwiftUI
import SwiftData

/// Today's full checklist, read only, over the welcome screen.
///
/// Deliberately an in-place overlay inside `IdleView` (not a sheet or
/// popover) with nothing that can take keyboard focus, so the hidden badge
/// reader field keeps first responder and a badge scanned while the list is
/// open is handled exactly as from the welcome screen. Closes on Close, on
/// a tap outside the card, and on its own after `idleTimeout` without a
/// touch. Renders nothing while `isPresented` is false.
struct ShiftTasksChecklistOverlay: View {
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(\.kioskTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Sign-offs saved on this iPad, laid over the plan so a tick shows as
    /// done before the server knows (`ShiftTasks.overlay`).
    @Query(sort: [SortDescriptor(\ShiftSignoff.signedAt)])
    private var localSignoffs: [ShiftSignoff]

    private var plan: ShiftPlan? { ShiftTasks.overlay(syncEngine.shiftPlan, signoffs: localSignoffs) }

    @Binding var isPresented: Bool

    static let idleTimeout: TimeInterval = 45

    /// Bumped by any touch inside; restarts the auto-close countdown.
    @State private var activity = 0

    var body: some View {
        ZStack {
            if isPresented {
                scrim
                    .transition(.opacity)
                LayoutModeReader { mode, size in
                    card(mode: mode, size: size)
                        .frame(width: size.width, height: size.height)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .task(id: activity) {
                    try? await Task.sleep(for: .seconds(Self.idleTimeout))
                    guard !Task.isCancelled else { return }
                    close()
                }
                .task {
                    await syncEngine.refreshShiftPlanIfStale(olderThan: 30, timeout: ShiftTasksIdlePanel.refreshTimeout)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isPresented)
    }

    private var scrim: some View {
        Color.black.opacity(0.5)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { close() }
            .accessibilityLabel("Close the checklist")
            .accessibilityAddTraits(.isButton)
    }

    // MARK: - Card

    private func card(mode: LayoutMode, size: CGSize) -> some View {
        let compact = mode == .compact
        let overview = ShiftTasksOverview.usable(plan)
        let width: CGFloat = switch mode {
        case .landscape: min(size.width - 96, 1040)
        case .portrait: size.width - 72
        case .compact: size.width - 24
        }
        let height: CGFloat = compact ? size.height - 24 : size.height - 72

        return VStack(alignment: .leading, spacing: compact ? 14 : 20) {
            header(overview: overview, mode: mode)

            if mode == .landscape {
                HStack(alignment: .top, spacing: 32) {
                    list(overview: overview, compact: false)
                    qrColumn(size: 240)
                        .padding(.top, 4)
                }
            } else if compact {
                // Too narrow for the code beside the title: it goes under
                // the list, centred, so the title keeps the full width.
                list(overview: overview, compact: true)
                qrColumn(size: 140, compact: true)
                    .frame(maxWidth: .infinity)
            } else {
                list(overview: overview, compact: false)
            }
        }
        .padding(compact ? 18 : 28)
        .frame(width: max(0, width), height: max(0, height), alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(theme.palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(theme.palette.surfaceStroke, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
        )
        // Any touch inside keeps it open; taps on the card never reach the
        // scrim behind it.
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .simultaneousGesture(TapGesture().onEnded { activity &+= 1 })
        .accessibilityAddTraits(.isModal)
    }

    private func header(overview: ShiftTasksOverview?, mode: LayoutMode) -> some View {
        let p = theme.palette
        let compact = mode == .compact
        return HStack(alignment: .top, spacing: compact ? 12 : 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "checklist")
                        .font(.system(size: compact ? 20 : 26, weight: .bold))
                        .foregroundStyle(p.accentText)
                        .accessibilityHidden(true)
                    Text("Today's checklist")
                        .font(theme.type.display(compact ? 24 : 32))
                        .tracking(theme.type.displayTracking(compact ? 24 : 32))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .accessibilityAddTraits(.isHeader)
                }
                Text(progressLine(overview))
                    .font(theme.type.body(compact ? 15 : 18, weight: .semibold))
                    .foregroundStyle(p.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if mode == .portrait {
                    scanCaption(compact: false)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if mode == .portrait {
                QRCodeView(url: ShiftTasks.checklistURL(), size: 180)
            }

            closeButton(compact: compact)
        }
    }

    private func closeButton(compact: Bool) -> some View {
        Button {
            Feedback.tap()
            close()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "xmark")
                    .font(.system(size: compact ? 13 : 15, weight: .bold))
                    .accessibilityHidden(true)
                Text("Close")
                    .lineLimit(1)
            }
        }
        .buttonStyle(SecondaryButtonStyle())
        .frame(width: compact ? 96 : 130)
        .accessibilityHint("Back to the welcome screen")
    }

    @ViewBuilder
    private func list(overview: ShiftTasksOverview?, compact: Bool) -> some View {
        if let overview {
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 8 : 10) {
                    ForEach(overview.sections) { section in
                        ShiftTaskSectionHeading(title: section.group.title, compact: compact)
                        ForEach(section.rows) { row in
                            ShiftTaskRowView(row: row, compact: compact)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollPhaseChange { _, phase in
                if phase != .idle { activity &+= 1 }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            // The header already says to tick tasks on the phone.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func qrColumn(size: CGFloat, compact: Bool = false) -> some View {
        VStack(spacing: compact ? 8 : 12) {
            QRCodeView(url: ShiftTasks.checklistURL(), size: size)
            scanCaption(compact: compact)
                .multilineTextAlignment(.center)
                .frame(width: compact ? 220 : size)
        }
    }

    /// "3 of 10 done today", with " · as of 9:41 AM" once the plan is more
    /// than 15 minutes old.
    private func progressLine(_ overview: ShiftTasksOverview?) -> String {
        guard let overview else { return "Tick your tasks on your phone" }
        guard let plan = syncEngine.shiftPlan else { return overview.progressLine }
        return ShiftTasks.withFreshness(overview.progressLine, fetchedAt: plan.fetchedAt, now: Date()) {
            KioskFormatters.shortTime.string(from: $0)
        }
    }

    private func scanCaption(compact: Bool) -> some View {
        Text("Scan to open your checklist on your phone")
            .font(theme.type.body(compact ? 13 : 15, weight: .semibold))
            .foregroundStyle(theme.palette.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func close() {
        isPresented = false
    }
}
