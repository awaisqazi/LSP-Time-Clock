import SwiftUI
import SwiftData

/// Coordinator clock-in: "Your tasks today" with a QR code for this
/// coordinator's own phone checklist (`?punch=`). Read only. Derived from
/// `syncEngine.shiftPlan`, so a fresher plan updates it in place. Without a
/// usable plan or any rows it shows the QR code and one line.
///
/// `showsQR: false` leaves the code out so the screen can pin
/// `ShiftTasksClockInQR` beside a scrolling list (landscape).
struct ShiftTasksClockInCard: View {
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(\.kioskTheme) private var theme
    @Environment(\.layoutMode) private var layoutMode

    /// Sign-offs saved on this iPad, laid over the plan so a tick shows as
    /// done before the server knows (`ShiftTasks.overlay`).
    @Query(sort: [SortDescriptor(\ShiftSignoff.signedAt)])
    private var localSignoffs: [ShiftSignoff]

    private var plan: ShiftPlan? { ShiftTasks.overlay(syncEngine.shiftPlan, signoffs: localSignoffs) }

    let punchID: UUID
    let employeeID: UUID?
    /// Opening tasks apply (see `ShiftTasks.opensAtClockIn`).
    let opened: Bool
    var showsQR: Bool = true

    private var isCompact: Bool { layoutMode == .compact }
    private var qrSize: CGFloat { layoutMode == .landscape ? 200 : 180 }

    private var tasks: ShiftTasksClockIn? {
        guard let plan, ShiftTasks.isUsable(plan) else { return nil }
        let tasks = ShiftTasksClockIn(plan: plan, punchID: punchID, employeeID: employeeID, opened: opened)
        return tasks.isEmpty ? nil : tasks
    }

    var body: some View {
        let tasks = self.tasks
        Group {
            if let tasks {
                if !showsQR {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            header
                            progress(tasks)
                        }
                        rows(tasks)
                    }
                } else if layoutMode == .landscape {
                    HStack(alignment: .top, spacing: 24) {
                        VStack(alignment: .leading, spacing: 14) {
                            header
                            rows(tasks)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        ShiftTasksClockInQR(punchID: punchID, size: qrSize)
                    }
                } else if isCompact {
                    VStack(alignment: .leading, spacing: 14) {
                        header
                        ShiftTasksClockInQR(punchID: punchID, size: qrSize).frame(maxWidth: .infinity)
                        rows(tasks)
                    }
                } else {
                    // Portrait: progress and caption beside the code, so the
                    // header is only as tall as the code.
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .top, spacing: 20) {
                            VStack(alignment: .leading, spacing: 8) {
                                header
                                progress(tasks)
                                caption
                                    .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            qrCode
                        }
                        rows(tasks)
                    }
                }
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // MARK: - Pieces

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "checklist")
                .font(.system(size: isCompact ? 18 : 21, weight: .bold))
                .foregroundStyle(theme.palette.accentText)
                .accessibilityHidden(true)
            Text("Your tasks today")
                .font(theme.type.title(isCompact ? 19 : 22))
                .foregroundStyle(theme.palette.text)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func progress(_ tasks: ShiftTasksClockIn) -> some View {
        Text(tasks.progressLine)
            .font(theme.type.body(isCompact ? 14 : 16, weight: .semibold))
            .foregroundStyle(theme.palette.textMuted)
    }

    private var caption: some View {
        Text(ShiftTasksClockInQR.caption)
            .font(theme.type.body(isCompact ? 14 : 15, weight: .semibold))
            .foregroundStyle(theme.palette.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var qrCode: some View {
        QRCodeView(
            url: ShiftTasks.checklistURL(punchID: punchID),
            size: qrSize,
            label: ShiftTasksClockInQR.label
        )
    }

    private func rows(_ tasks: ShiftTasksClockIn) -> some View {
        VStack(alignment: .leading, spacing: isCompact ? 8 : 10) {
            if !tasks.opening.isEmpty {
                ShiftTaskSectionHeading(title: ShiftTaskGroup.opening.title, compact: isCompact)
                ForEach(tasks.opening) { ShiftTaskRowView(row: $0, compact: isCompact) }
            }
            if !tasks.shift.isEmpty {
                ShiftTaskSectionHeading(title: ShiftTaskGroup.shift.title, compact: isCompact)
                ForEach(tasks.shift) { ShiftTaskRowView(row: $0, compact: isCompact) }
            }
            if !tasks.closing.isEmpty {
                ShiftTaskSectionHeading(title: "If you are closing", compact: isCompact)
                ForEach(tasks.closing) { ShiftTaskRowView(row: $0, compact: isCompact, quiet: true) }
            }
        }
    }

    private var emptyState: some View {
        let text = VStack(alignment: .leading, spacing: 8) {
            header
            Text("Tick your tasks on your phone")
                .font(theme.type.body(isCompact ? 16 : 18, weight: .semibold))
                .foregroundStyle(theme.palette.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        return Group {
            if !showsQR {
                text
            } else if isCompact {
                VStack(alignment: .leading, spacing: 14) {
                    text
                    ShiftTasksClockInQR(punchID: punchID, size: qrSize)
                }
            } else {
                HStack(alignment: .center, spacing: 20) {
                    text
                    ShiftTasksClockInQR(punchID: punchID, size: qrSize)
                }
            }
        }
    }
}

/// The coordinator's own checklist QR code with its caption. Part of
/// `ShiftTasksClockInCard`, or pinned on its own beside the list.
struct ShiftTasksClockInQR: View {
    @Environment(\.kioskTheme) private var theme
    @Environment(\.layoutMode) private var layoutMode

    static let caption = "Scan to tick these on your phone"
    static let label = "QR code: open your own shift checklist"

    let punchID: UUID
    var size: CGFloat

    var body: some View {
        VStack(spacing: 10) {
            QRCodeView(
                url: ShiftTasks.checklistURL(punchID: punchID),
                size: size,
                label: Self.label
            )
            Text(Self.caption)
                .font(theme.type.body(layoutMode == .compact ? 14 : 15, weight: .semibold))
                .foregroundStyle(theme.palette.textMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: max(size, 180))
        }
    }
}
