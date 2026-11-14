import Foundation
import SwiftData

/// What a badge read means for the punch flow. Shared by the scan screen
/// and the welcome screen's direct badge taps so both behave identically.
enum PunchResolution: Equatable {
    /// Known, active staff: go to verification.
    case verify(employeeID: UUID, missedPunchFrom: Date?)
    /// Known badge on a deactivated profile: refuse, never register.
    case deactivated
    /// Nobody owns this tag: offer registration.
    case unknown(tag: String)
}

enum PunchResolver {
    /// Pure lookup: what should happen for an already-normalized tag.
    static func resolve(tag: String, in context: ModelContext) -> PunchResolution {
        guard let employee = EmployeeLookup.byRFID(tag, in: context) else {
            return .unknown(tag: tag)
        }
        // A known-but-deactivated badge must not punch, and must not fall
        // through to registration (which would try to enrol an
        // already-owned tag).
        guard employee.isActive else { return .deactivated }
        return .verify(employeeID: employee.id, missedPunchFrom: missedPunch(for: employee))
    }

    /// Normalizes a raw reader string, resolves it, plays the matching cue
    /// and navigates. Returns false (and does nothing) for an empty read.
    @discardableResult
    static func handle(rawScan raw: String, in context: ModelContext, coordinator: AppCoordinator) -> Bool {
        let tag = RFIDTag.normalize(raw)
        guard !tag.isEmpty else { return false }

        switch resolve(tag: tag, in: context) {
        case let .verify(employeeID, missed):
            Feedback.cardRecognized()
            coordinator.go(to: .verifying(employeeID: employeeID, missedPunchFrom: missed))
        case .deactivated:
            Feedback.warning()
            coordinator.showToast(
                "This badge is deactivated. Please see a coordinator.",
                style: .warning,
                duration: 5
            )
            coordinator.goHome()
        case let .unknown(tag):
            Feedback.cardUnknown()
            coordinator.go(to: .registering(rfid: tag))
        }
        return true
    }

    /// An open shift that started on an earlier day is a missed clock-out.
    static func missedPunch(for employee: Employee) -> Date? {
        let openest = employee.punchLogs
            .filter { $0.isOpen }
            .max { $0.clockInTime < $1.clockInTime }
        guard let openest, !Calendar.current.isDateInToday(openest.clockInTime) else { return nil }
        return openest.clockInTime
    }
}
