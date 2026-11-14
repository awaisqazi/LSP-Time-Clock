import SwiftUI
import SwiftData
import UIKit

// Shared building blocks for the admin screens (Overview, Roster,
// Timesheets, Audit, employee detail). Kept out of the individual screens
// so the same rule — missed-punch threshold, force-out bookkeeping, pill
// colours, touch-target sizes — can't drift between them.

// MARK: - Admin session state

/// UI state that has to outlive the admin dashboard view itself.
///
/// Opening a person's detail (or Badge Station) swaps the whole dashboard
/// out of `ContentView`, so plain `@State` on the roster would come back
/// empty. Holding the roster's search text and status filter here keeps
/// them when the admin returns. It is reset whenever the admin session
/// ends (Lock, the detail screen's Lock button, or the app going to the
/// background) so the next admin starts clean.
@Observable
@MainActor
final class AdminSessionState {
    static let shared = AdminSessionState()

    var rosterSearch: String = ""
    var rosterFilter: RosterStatusFilter = .active

    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?

    private init() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { AdminSessionState.shared.reset() }
        }
    }

    func reset() {
        rosterSearch = ""
        rosterFilter = .active
    }
}

enum RosterStatusFilter: String, CaseIterable, Identifiable {
    case active = "Active"
    case inactive = "Inactive"
    case all = "All"
    var id: String { rawValue }
}

// MARK: - Cached formatters

/// DateFormatters are expensive to build; list rows used to create two per
/// row per render. These are built once.
enum AdminDateFormat {
    /// "Mon, Nov 9"
    static let weekdayDay: DateFormatter = make("EEE, MMM d")
    /// "Nov 9"
    static let monthDay: DateFormatter = make("MMM d")
    /// "9:05 AM"
    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()
    /// "Mon 9:05 AM"
    static let weekdayTime: DateFormatter = make("EEE h:mm a")
    /// "2026-11-09"
    static let isoDay: DateFormatter = make("yyyy-MM-dd")
    /// "20261109"
    static let compactDay: DateFormatter = make("yyyyMMdd")
    /// "20261109-140501"
    static let fileStamp: DateFormatter = make("yyyyMMdd-HHmmss")

    private static func make(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        return f
    }
}

// MARK: - Pills and badges

/// The shift-role chip used on Overview tiles and Timesheet rows: gold for
/// instructor shifts, tan for coordinator shifts. Text is always dark ink.
struct ShiftRolePill: View {
    let role: ShiftRole

    var body: some View {
        Text(role.displayName.uppercased())
            .font(.system(size: 10, weight: .heavy, design: .rounded))
            .tracking(1.2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(role == .instructor
                               ? AnyShapeStyle(Theme.brandGradient)
                               : AnyShapeStyle(Theme.tan.opacity(0.45)))
            )
            .foregroundStyle(Theme.text)
            .accessibilityLabel("\(role.displayName) shift")
    }
}

/// Small uppercase status capsule (IN / OUT / NO BADGE / INACTIVE). The
/// text colour is passed separately from the fill so gold / tan fills never
/// end up as low-contrast text.
struct AdminStatusBadge: View {
    let text: String
    var ink: Color
    var fill: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .heavy, design: .rounded))
            .tracking(1.5)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(fill))
            .foregroundStyle(ink)
    }
}

// MARK: - Empty state

struct AdminEmptyState: View {
    let icon: String
    let title: String
    var message: String? = nil
    var iconTint: Color = Theme.textFaint
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(iconTint)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 15, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textFaint)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.goldInk)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Touch targets

extension View {
    /// Pads a small control out to Apple's 44 x 44 pt minimum hit area
    /// without changing how it looks.
    func adminHitTarget() -> some View {
        frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// Equal-height action buttons for admin screens (the kiosk's Primary /
/// Secondary styles differ in height, which looks broken side by side).
/// `prominent` gets the brand gradient; text is always dark ink unless the
/// label sets its own colour (e.g. danger red).
struct AdminActionButtonStyle: ButtonStyle {
    var prominent: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .bold, design: .rounded))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(prominent ? AnyShapeStyle(Theme.brandGradient) : AnyShapeStyle(Theme.surface))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(prominent ? Color.clear : Theme.surfaceStroke, lineWidth: 1.5)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Plain card-row button style with a press highlight; rows using it get a
/// full-width hit area via `contentShape` at the call site.
struct AdminRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Missed punches (shared by Overview and Audit)

/// The single definition of a "missed punch": a shift still open more than
/// 12 hours after clock-in (almost certainly a forgotten clock-out).
enum MissedPunches {
    static let threshold: TimeInterval = 12 * 3600

    static func isMissed(_ log: PunchLog, now: Date) -> Bool {
        log.isOpen && log.clockInTime < now.addingTimeInterval(-threshold)
    }

    /// Oldest first — the most overdue shift is the most urgent.
    static func missed(in logs: [PunchLog], now: Date) -> [PunchLog] {
        logs.filter { isMissed($0, now: now) }
            .sorted { $0.clockInTime < $1.clockInTime }
    }

    /// Closes the shift now and flags it as forced. Follows the usual
    /// mutate → markDirty → save → Feedback → toast order.
    static func forceOut(_ log: PunchLog, context: ModelContext, coordinator: AppCoordinator) {
        let name = log.employee?.displayName ?? "shift"
        log.clockOutTime = .now
        log.wasForcedOut = true
        log.markDirty()
        // The punch is what payroll needs uploaded. `isCurrentlyClockedIn`
        // has no server column, so dirtying the employee here would only
        // re-push a stale profile over the portal's newer copy. Re-derive it
        // from any *other* open shift rather than assuming false.
        if let employee = log.employee {
            employee.isCurrentlyClockedIn = employee.punchLogs.contains { $0 !== log && $0.isOpen }
        }
        do {
            try context.save()
        } catch {
            context.rollback()
            Feedback.error()
            coordinator.showToast("Couldn't force out \(name): \(error.localizedDescription)", style: .error)
            return
        }
        Feedback.success()
        coordinator.showToast("Forced out \(name).", style: .success)
    }
}

/// One missed-punch row with an inline, two-step Force Out.
///
/// Force Out used to fire on a single tap. It now opens a confirmation
/// strip under the row. The strip's *Cancel* button carries
/// `.keyboardShortcut(.defaultAction)`, so a hardware Return — which a USB
/// badge reader sends after every scan — cancels rather than forcing
/// anyone out. The destructive button has no keyboard shortcut. Only one
/// row can be confirming at a time (`pendingID` is shared by the list).
struct MissedPunchRow: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AppCoordinator.self) private var coordinator

    let log: PunchLog
    let now: Date
    @Binding var pendingID: UUID?
    /// When set, a pencil button opens the punch editor.
    var onEdit: ((PunchLog) -> Void)? = nil

    private var isConfirming: Bool { pendingID == log.id }
    private var name: String { log.employee?.displayName ?? "Unknown" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Side by side when the name fits on one line next to the
            // buttons; otherwise the buttons drop below so long names
            // aren't cut ("…de la C…") in half-width cards.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    summary(singleLine: true)
                    Spacer(minLength: 8)
                    buttons
                }
                VStack(alignment: .leading, spacing: 10) {
                    summary(singleLine: false)
                    HStack(spacing: 12) {
                        buttons
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 48)
                }
            }

            if isConfirming {
                confirmStrip
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.warning.opacity(isConfirming ? 0.16 : 0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.warning.opacity(isConfirming ? 0.9 : 0.4), lineWidth: isConfirming ? 2 : 1)
                )
        )
    }

    private func summary(singleLine: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Theme.goldInk)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Theme.warning.opacity(0.22)))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(singleLine ? 1 : 3)
                    .fixedSize(horizontal: singleLine, vertical: !singleLine)
                Text("In since \(AdminDateFormat.weekdayTime.string(from: log.clockInTime)) · open \(DurationFormat.short(now.timeIntervalSince(log.clockInTime)))")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(singleLine ? 1 : 3)
                    .fixedSize(horizontal: singleLine, vertical: !singleLine)
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if !isConfirming {
            Button {
                withAnimation(.snappy(duration: 0.2)) { pendingID = log.id }
                Feedback.tap()
            } label: {
                Text("Force Out")
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(Theme.gold))
                    .contentShape(Capsule())
            }
            .buttonStyle(AdminRowButtonStyle())
            .accessibilityHint("Asks for confirmation before clocking \(name) out.")
        }

        if let onEdit {
            Button {
                onEdit(log)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Theme.surface))
                    .overlay(Circle().stroke(Theme.surfaceStroke, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(AdminRowButtonStyle())
            .accessibilityLabel("Edit \(name)'s punch")
        }
    }

    private var confirmStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Clock \(name) out now?")
                .font(.system(size: 15, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.text)
            Text("Records a clock-out at the current time, marked as forced. The time can be corrected afterwards in the punch editor.")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { pendingID = nil }
                } label: {
                    Text("Cancel")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(Theme.surface))
                        .overlay(Capsule().stroke(Theme.surfaceStroke, lineWidth: 1.5))
                        .contentShape(Capsule())
                }
                .buttonStyle(AdminRowButtonStyle())
                // Return (e.g. from a badge reader) cancels — never forces out.
                .keyboardShortcut(.defaultAction)

                Button {
                    pendingID = nil
                    MissedPunches.forceOut(log, context: modelContext, coordinator: coordinator)
                } label: {
                    Text("Force Out")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(Theme.danger))
                        .contentShape(Capsule())
                }
                .buttonStyle(AdminRowButtonStyle())
                .accessibilityLabel("Confirm force out for \(name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
