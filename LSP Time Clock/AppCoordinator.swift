import SwiftUI
import Observation

enum ScanPurpose: Equatable {
    case punch
}

/// Where Badge Station goes when the admin taps Done.
enum BadgeStationReturn: Equatable {
    case admin
    case employeeDetail(UUID)
}

enum AppMode: Equatable {
    case idle
    case scanning(ScanPurpose)
    case registering(rfid: String)
    case verifying(employeeID: UUID, missedPunchFrom: Date?)
    /// `employeeID` / `punchID` are only carried so the success screen can
    /// look up the receipts written for *this* punch and hold there until any
    /// unacknowledged announcement is dismissed. They default to nil for the
    /// call sites (e.g. registration) that have nothing to acknowledge, which
    /// keeps every existing `go(to:)` untouched.
    case punchSuccess(name: String, didClockIn: Bool, employeeID: UUID? = nil, punchID: UUID? = nil)
    case adminPIN
    case admin
    case adminEmployeeDetail(employeeID: UUID)
    /// Full-screen admin flow for handing out RFID badges. `focus` opens it
    /// with that employee already selected; `returnTo` is where Done goes.
    case badgeStation(focus: UUID? = nil, returnTo: BadgeStationReturn = .admin)
}

@Observable
@MainActor
final class AppCoordinator {
    static let adminPIN = "2468"
    static let autoResetInterval: TimeInterval = 30
    /// Inactivity allowed while a coordinator works through the shift-tasks
    /// card at clock-out. Every tap restarts it, like the 30-second one.
    static let shiftTasksResetInterval: TimeInterval = 180

    var mode: AppMode = .idle
    var toast: ToastMessage?

    /// The admin dashboard's sidebar selection. Lives here rather than as
    /// @State on the dashboard because full-screen detours (employee
    /// detail, Badge Station) tear the dashboard down; keeping it here means
    /// coming back lands on the section the admin left (e.g. Roster), not
    /// Overview. Reset to Overview whenever the kiosk returns to Idle, so
    /// the next admin login starts fresh.
    var adminSection: AdminSection? = .overview

    /// Set to `true` while a system modal (PhotosPicker, fileImporter, camera,
    /// share sheet, etc.) is being presented. While true, scenePhase changes
    /// caused by the OS handing the scene to that modal are ignored — they
    /// are not treated as the user leaving the app, so the kiosk lock does
    /// not fire and the auto-reset timer does not run.
    var isPresentingSystemModal: Bool = false

    /// True while the verification screen is showing an announcement the
    /// employee hasn't acknowledged yet. See `restartResetTimerIfNeeded`.
    private(set) var requiresAcknowledgement: Bool = false

    func setRequiresAcknowledgement(_ value: Bool) {
        guard requiresAcknowledgement != value else { return }
        requiresAcknowledgement = value
        restartResetTimerIfNeeded()
    }

    /// True while the verification screen shows the shift-tasks card: the
    /// auto-reset stretches to `shiftTasksResetInterval` (scoped to
    /// `.verifying`, like the acknowledgement hold).
    private(set) var isShowingShiftTasks: Bool = false

    func setShowingShiftTasks(_ value: Bool) {
        guard isShowingShiftTasks != value else { return }
        isShowingShiftTasks = value
        restartResetTimerIfNeeded()
    }

    /// Hook the App wires to the sync engine at launch. Every trip back to
    /// the Idle screen is a safe, no-one-is-mid-punch moment to talk to the
    /// cloud, so that's where the opportunistic sync is triggered from. Kept
    /// as a closure rather than a direct reference so the coordinator stays
    /// ignorant of networking entirely.
    var onReturnHome: (() -> Void)?

    private var resetTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    struct ToastMessage: Equatable, Identifiable {
        let id = UUID()
        var text: String
        var style: Style
        enum Style { case success, warning, error, info }
    }

    func go(to newMode: AppMode) {
        mode = newMode
        restartResetTimerIfNeeded()
    }

    func goHome() {
        go(to: .idle)
        adminSection = .overview
        onReturnHome?()
    }

    /// Fire the same debounced, opportunistic sync that returning home
    /// triggers — for admin flows (Badge Station) that finish a burst of
    /// edits without passing through Idle.
    func requestSync() {
        onReturnHome?()
    }

    func userActivity() {
        restartResetTimerIfNeeded()
    }

    func setPresentingSystemModal(_ presenting: Bool) {
        isPresentingSystemModal = presenting
        // Pausing/resuming any pending reset timer keeps the admin's place
        // while a system picker is up (which can take a while to dismiss).
        restartResetTimerIfNeeded()
    }

    /// Invoked from `ContentView` whenever `scenePhase` changes. When the
    /// scene goes inactive/background, the app locks itself back to the idle
    /// screen — admins must re-enter the PIN to return to the dashboard.
    /// Skipped while a system modal is being presented so iPad picker/file
    /// importer flows don't trigger an unwanted lock.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            return
        case .inactive, .background:
            if isPresentingSystemModal { return }
            lockToIdle()
        @unknown default:
            return
        }
    }

    private func lockToIdle() {
        switch mode {
        case .idle, .punchSuccess:
            return
        default:
            // Through goHome so the return-home sync hook fires (and any
            // pending reset timer is cancelled) exactly as the Lock button
            // does.
            goHome()
        }
    }

    private func restartResetTimerIfNeeded() {
        resetTask?.cancel()
        resetTask = nil

        // Don't auto-reset while a system modal is presented (the user
        // could be browsing the photo library for longer than 30s).
        if isPresentingSystemModal { return }

        // An unacknowledged announcement holds the verification screen
        // open — reading can't be raced against a 30-second clock. The
        // hold is scoped to `.verifying` so a stale flag can never freeze
        // any other kiosk screen; Cancel (no punch recorded) remains the
        // escape hatch if someone badges and walks away.
        if requiresAcknowledgement, case .verifying = mode { return }

        let needs: Bool
        switch mode {
        // Idle states: no timer needed (already at the destination).
        case .idle, .punchSuccess:
            needs = false
        // Admin sessions: kiosk should stay open until the admin
        // explicitly locks via the Lock button or the scene ends
        // (app backgrounded / device locked). `handleScenePhaseChange`
        // takes care of the latter.
        //
        // Registration is grouped here even though it's triggered by a
        // customer-facing card scan: filling in name/email/photo is a
        // deliberate, admin-supervised data-entry flow that routinely
        // takes longer than the 30-second kiosk timeout. Letting it
        // auto-reset would discard the half-typed form. The Cancel
        // button or scenePhase change still gets it back to idle.
        case .admin, .adminEmployeeDetail, .badgeStation, .registering:
            needs = false
        // Customer-facing kiosk states: reset after inactivity so the
        // next person walking up sees a clean Idle screen.
        case .scanning, .verifying, .adminPIN:
            needs = true
        }
        guard needs else { return }

        var interval = Self.autoResetInterval
        if isShowingShiftTasks, case .verifying = mode { interval = Self.shiftTasksResetInterval }

        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard let self, !Task.isCancelled else { return }
            self.goHome()
        }
    }

    func showToast(_ text: String, style: ToastMessage.Style = .info, duration: TimeInterval = 2.5) {
        toastTask?.cancel()
        let message = ToastMessage(text: text, style: style)
        toast = message
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            if self.toast?.id == message.id { self.toast = nil }
        }
    }
}
