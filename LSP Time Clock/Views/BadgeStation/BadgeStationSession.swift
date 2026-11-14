import SwiftUI
import SwiftData
import Observation

/// All of Badge Station's behaviour, kept out of the views so the rules
/// (what a scan does, when to confirm, how undo restores tags) live in one
/// readable place.
///
/// Persistence rules, which everything below follows:
/// * Every change is `mutate → markDirty() → try save()`. A failed save is
///   rolled back and reported; success is never claimed for it.
/// * `Employee.rfidTag` is `@Attribute(.unique)`. Two rows must never hold
///   the same tag, not even between two statements of one save, so a badge
///   that moves between people is first replaced on the old owner by a
///   fresh placeholder and *saved*, and only then given to the new owner.
@Observable
@MainActor
final class BadgeStationSession {

    // MARK: - Types

    enum Pacing: String, CaseIterable, Identifiable {
        case downTheList
        case pickEachTime
        var id: String { rawValue }
        var title: String {
            switch self {
            case .downTheList:  "Go down the list"
            case .pickEachTime: "Pick each time"
            }
        }
    }

    enum ListFilter: Hashable {
        case needsBadge, hasBadge, all
    }

    struct BadgeChange: Equatable {
        let employeeID: UUID
        let before: String
        let after: String
    }

    enum ActionKind {
        case assign, move, replace, remove
    }

    struct LoggedAction: Identifiable {
        let id = UUID()
        let kind: ActionKind
        let date: Date
        /// The person the action was *for* (the selected person).
        let employeeID: UUID
        let employeeName: String
        let summary: String
        /// In the order they were applied; undo walks them backwards.
        let changes: [BadgeChange]
        var undone = false
    }

    enum Prompt: Equatable {
        case move(tag: String, ownerID: UUID, ownerName: String, ownerInactive: Bool, targetID: UUID)
        case replace(newTag: String, oldTag: String, targetID: UUID)
        case remove(tag: String, targetID: UUID)
    }

    struct PendingRepeat: Equatable {
        let tag: String
        let reason: String
        let firstReadAt: Date
    }

    struct HeldBadge: Equatable {
        let tag: String
        let heldAt: Date
    }

    struct Outcome: Identifiable, Equatable {
        enum Style { case success, info, warning, error }
        let id = UUID()
        var style: Style
        var title: String
        var detail: String?
        /// Offer a "Show <name>" button that selects this person.
        var showEmployeeID: UUID?
        var showEmployeeName: String?
        /// Offer Undo next to this outcome (only while it is still the
        /// latest, not-yet-undone action).
        var undoActionID: UUID?
    }

    // MARK: - Tunables

    /// Identical reads closer together than this are one physical tap that
    /// the reader reported twice.
    static let duplicateWindow: TimeInterval = 2.0
    /// For the "tap the same badge again" check on unusual reads, a repeat
    /// sooner than this is treated as the reader double-firing rather than
    /// the operator deliberately re-tapping. Shorter than `duplicateWindow`
    /// so a quick deliberate re-tap isn't swallowed.
    static let repeatMinimumGap: TimeInterval = 0.8
    static let holdLifetime: Duration = .seconds(60)
    static let repeatLifetime: Duration = .seconds(30)
    static let logLimit = 50

    // MARK: - State

    var pacing: Pacing = .downTheList
    var filter: ListFilter = .needsBadge
    private(set) var selectedID: UUID?
    private(set) var prompt: Prompt?
    private(set) var pendingRepeat: PendingRepeat?
    private(set) var held: HeldBadge?
    private(set) var outcome: Outcome?
    /// Newest first.
    private(set) var log: [LoggedAction] = []
    private(set) var badgedThisSession: Set<UUID> = []
    /// Set when a scan arrived while a confirmation was showing.
    private(set) var ignoredScanWhilePrompting = false
    /// Bumped whenever the list should scroll the selection into view.
    private(set) var scrollRequest = 0

    @ObservationIgnored private var lastAcceptedTag: String?
    @ObservationIgnored private var lastAcceptedAt: Date = .distantPast
    @ObservationIgnored private var isProcessing = false
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var repeatTask: Task<Void, Never>?
    @ObservationIgnored private var didStart = false

    var canUndo: Bool { log.first.map { !$0.undone } ?? false }

    // MARK: - Lifecycle

    func start(focus: UUID?, context: ModelContext) {
        guard !didStart else { return }
        didStart = true
        guard let focus, let employee = EmployeeLookup.byID(focus, in: context) else { return }
        selectedID = focus
        // Opened for one specific person (from their detail screen): don't
        // silently move on to someone else after their badge is assigned.
        pacing = .pickEachTime
        // Make sure the focused person is actually visible in the list.
        filter = (employee.isActive && employee.isPendingOnboarding) ? .needsBadge : .all
        scrollRequest &+= 1
    }

    // MARK: - Selection

    /// A row was tapped. If a badge is being held, it goes to this person
    /// (subject to the same checks a scan would get).
    func select(_ id: UUID?, context: ModelContext, applyHold: Bool = true) {
        prompt = nil
        ignoredScanWhilePrompting = false
        clearRepeat()
        selectedID = id
        Feedback.tap()

        guard applyHold, let id, let badge = held,
              let target = EmployeeLookup.byID(id, in: context) else { return }
        clearHold()

        if let owner = EmployeeLookup.byRFID(badge.tag, in: context) {
            // Someone got this badge while it was held.
            report(.warning, "Badge \(badge.tag) already belongs to \(owner.displayName)",
                   detail: "Nothing changed. Scan it again if it should move.")
            return
        }
        if target.hasAssignedCard {
            prompt = .replace(newTag: badge.tag, oldTag: target.rfidTag, targetID: target.id)
            Feedback.warning()
        } else {
            assign(badge.tag, to: target, context: context)
        }
    }

    func clearSelection() {
        prompt = nil
        ignoredScanWhilePrompting = false
        clearRepeat()
        selectedID = nil
        Feedback.tap()
    }

    // MARK: - Scans

    func handleScan(_ raw: String, context: ModelContext, now: Date = .now) {
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }

        let tag = RFIDTag.normalize(raw)
        guard !tag.isEmpty else { return }

        // 1. Waiting for the confirming second read of an unusual badge.
        if let pending = pendingRepeat {
            if tag == pending.tag {
                if now.timeIntervalSince(pending.firstReadAt) < Self.repeatMinimumGap {
                    return // reader double-fire, not a deliberate re-tap
                }
                clearRepeat()
                markAccepted(tag, at: now)
                process(tag, verified: true, context: context)
            } else {
                clearRepeat()
                markAccepted(tag, at: now)
                Feedback.warning()
                report(.warning, "Reads didn't match — nothing assigned",
                       detail: "First read \(pending.tag), second read \(tag). Tap the badge again to start over.")
            }
            return
        }

        // 2. Reader double-fire of something we already acted on.
        if tag == lastAcceptedTag, now.timeIntervalSince(lastAcceptedAt) < Self.duplicateWindow {
            return
        }

        // 3. A confirmation is on screen: a scan must never answer it.
        if prompt != nil {
            ignoredScanWhilePrompting = true
            Feedback.warning()
            return
        }

        markAccepted(tag, at: now)
        process(tag, verified: false, context: context)
    }

    private func markAccepted(_ tag: String, at date: Date) {
        lastAcceptedTag = tag
        lastAcceptedAt = date
    }

    private func process(_ tag: String, verified: Bool, context: ModelContext) {
        let target = selectedID.flatMap { EmployeeLookup.byID($0, in: context) }
        if selectedID != nil, target == nil { selectedID = nil } // deleted meanwhile

        // Known badge: never silently reassign.
        if let owner = EmployeeLookup.byRFID(tag, in: context) {
            let inactiveNote = owner.isActive ? "" : " (inactive)"
            if let target, target.id == owner.id {
                Feedback.success()
                report(.success, "This is already \(owner.displayName)'s badge",
                       detail: "Badge \(tag) reads correctly.")
            } else if let target {
                prompt = .move(tag: tag, ownerID: owner.id, ownerName: owner.displayName,
                               ownerInactive: !owner.isActive, targetID: target.id)
                Feedback.warning()
            } else {
                Feedback.cardRecognized()
                var o = Outcome(style: .info,
                                title: "Badge \(tag) belongs to \(owner.displayName)\(inactiveNote)")
                o.showEmployeeID = owner.id
                o.showEmployeeName = owner.firstName.isEmpty ? owner.displayName : owner.firstName
                outcome = o
            }
            return
        }

        // Unknown badge that doesn't look like the others: read it twice.
        if !verified, case .unusual(let reason) = RFIDTag.assess(tag, against: dominantFormat(context)) {
            pendingRepeat = PendingRepeat(tag: tag, reason: reason, firstReadAt: .now)
            scheduleRepeatExpiry(for: tag)
            Feedback.warning()
            return
        }

        guard let target else {
            held = HeldBadge(tag: tag, heldAt: .now)
            scheduleHoldExpiry(for: tag)
            Feedback.cardRecognized()
            return
        }

        if target.hasAssignedCard {
            prompt = .replace(newTag: tag, oldTag: target.rfidTag, targetID: target.id)
            Feedback.warning()
        } else {
            assign(tag, to: target, context: context)
        }
    }

    private func dominantFormat(_ context: ModelContext) -> RFIDTag.Format? {
        let all = (try? context.fetch(FetchDescriptor<Employee>())) ?? []
        return RFIDTag.dominantFormat(among: all.map(\.rfidTag))
    }

    // MARK: - Mutations

    private func assign(_ tag: String, to target: Employee, context: ModelContext) {
        let before = target.rfidTag
        target.rfidTag = tag
        target.markDirty()
        do {
            try context.save()
        } catch {
            context.rollback()
            fail("Couldn't save — badge \(tag) was NOT assigned to \(target.displayName).", error)
            return
        }
        let action = record(.assign, for: target,
                            summary: "Badge \(tag) → \(target.displayName)",
                            changes: [BadgeChange(employeeID: target.id, before: before, after: tag)])
        badgedThisSession.insert(target.id)
        Feedback.success()
        var o = Outcome(style: .success, title: "\(target.displayName) now has badge \(tag)")
        o.undoActionID = action.id
        outcome = o
        advance(after: target, context: context)
    }

    func confirmPrompt(context: ModelContext) {
        guard let current = prompt else { return }
        prompt = nil
        ignoredScanWhilePrompting = false

        switch current {
        case let .move(tag, ownerID, _, _, targetID):
            performMove(tag: tag, ownerID: ownerID, targetID: targetID, context: context)
        case let .replace(newTag, oldTag, targetID):
            performReplace(newTag: newTag, oldTag: oldTag, targetID: targetID, context: context)
        case let .remove(tag, targetID):
            performRemove(tag: tag, targetID: targetID, context: context)
        }
    }

    func cancelPrompt() {
        guard let current = prompt else { return }
        prompt = nil
        ignoredScanWhilePrompting = false
        Feedback.tap()
        switch current {
        case let .move(tag, _, ownerName, _, _):
            report(.info, "Kept badge \(tag) with \(ownerName)", detail: "Nothing changed.")
        case .replace, .remove:
            report(.info, "Cancelled — nothing changed", detail: nil)
        }
    }

    func requestRemove(for employee: Employee) {
        guard employee.hasAssignedCard else { return }
        clearRepeat()
        clearHold()
        ignoredScanWhilePrompting = false
        prompt = .remove(tag: employee.rfidTag, targetID: employee.id)
        Feedback.tap()
    }

    private func performMove(tag: String, ownerID: UUID, targetID: UUID, context: ModelContext) {
        guard let owner = EmployeeLookup.byID(ownerID, in: context), owner.rfidTag == tag,
              let target = EmployeeLookup.byID(targetID, in: context) else {
            fail("Nothing moved — that badge changed hands in the meantime. Scan it again.", nil)
            return
        }
        let wasPending = target.isPendingOnboarding
        let targetBefore = target.rfidTag
        let ownerPlaceholder = Employee.makePendingTag()

        // Step 1: free the tag on the old owner and commit that alone.
        owner.rfidTag = ownerPlaceholder
        owner.markDirty()
        do {
            try context.save()
        } catch {
            context.rollback()
            fail("Couldn't save — badge \(tag) is still \(owner.displayName)'s.", error)
            return
        }

        // Step 2: give it to the new owner.
        target.rfidTag = tag
        target.markDirty()
        do {
            try context.save()
        } catch {
            context.rollback()
            // Put it back where it was so nobody ends up badge-less by
            // accident.
            owner.rfidTag = tag
            owner.markDirty()
            do {
                try context.save()
                fail("Couldn't save — badge \(tag) stays with \(owner.displayName).", error)
            } catch {
                context.rollback()
                fail("Couldn't save. Badge \(tag) was removed from \(owner.displayName) but NOT given to \(target.displayName). Assign it again.", error)
            }
            return
        }

        let action = record(.move, for: target,
                            summary: "Badge \(tag) moved from \(owner.displayName) → \(target.displayName)",
                            changes: [
                                BadgeChange(employeeID: owner.id, before: tag, after: ownerPlaceholder),
                                BadgeChange(employeeID: target.id, before: targetBefore, after: tag),
                            ])
        badgedThisSession.insert(target.id)
        badgedThisSession.remove(owner.id)
        Feedback.success()
        var o = Outcome(style: .success, title: "\(target.displayName) now has badge \(tag)",
                        detail: "\(owner.displayName) no longer has a badge.")
        o.undoActionID = action.id
        outcome = o
        if wasPending { advance(after: target, context: context) }
    }

    private func performReplace(newTag: String, oldTag: String, targetID: UUID, context: ModelContext) {
        guard let target = EmployeeLookup.byID(targetID, in: context), target.rfidTag == oldTag else {
            fail("Nothing replaced — this person's badge changed in the meantime.", nil)
            return
        }
        if let owner = EmployeeLookup.byRFID(newTag, in: context) {
            fail("Nothing replaced — badge \(newTag) now belongs to \(owner.displayName).", nil)
            return
        }
        target.rfidTag = newTag
        target.markDirty()
        do {
            try context.save()
        } catch {
            context.rollback()
            fail("Couldn't save — \(target.displayName) still has badge \(oldTag).", error)
            return
        }
        let action = record(.replace, for: target,
                            summary: "Badge \(oldTag) replaced with \(newTag) for \(target.displayName)",
                            changes: [BadgeChange(employeeID: target.id, before: oldTag, after: newTag)])
        badgedThisSession.insert(target.id)
        Feedback.success()
        var o = Outcome(style: .success, title: "\(target.displayName) now has badge \(newTag)",
                        detail: "Old badge \(oldTag) no longer works.")
        o.undoActionID = action.id
        outcome = o
    }

    private func performRemove(tag: String, targetID: UUID, context: ModelContext) {
        guard let target = EmployeeLookup.byID(targetID, in: context), target.rfidTag == tag else {
            fail("Nothing removed — this person's badge changed in the meantime.", nil)
            return
        }
        let placeholder = Employee.makePendingTag()
        target.rfidTag = placeholder
        target.markDirty()
        do {
            try context.save()
        } catch {
            context.rollback()
            fail("Couldn't save — \(target.displayName) still has badge \(tag).", error)
            return
        }
        let action = record(.remove, for: target,
                            summary: "Badge \(tag) removed from \(target.displayName)",
                            changes: [BadgeChange(employeeID: target.id, before: tag, after: placeholder)])
        badgedThisSession.remove(target.id)
        Feedback.success()
        var o = Outcome(style: .success, title: "Removed badge \(tag) from \(target.displayName)",
                        detail: "That badge is free to give to someone else.")
        o.undoActionID = action.id
        outcome = o
    }

    // MARK: - Undo

    /// Restores the exact previous tags of the most recent action. Each step
    /// is saved on its own, newest change first, so a tag is always freed
    /// before it is handed back.
    func undoLast(context: ModelContext) {
        guard let action = log.first, !action.undone else { return }
        prompt = nil
        ignoredScanWhilePrompting = false
        clearRepeat()
        clearHold()

        // Refuse if anything involved has changed since (e.g. a sync).
        for change in action.changes {
            guard let e = EmployeeLookup.byID(change.employeeID, in: context), e.rfidTag == change.after else {
                fail("Can't undo — badges involved have changed since.", nil)
                return
            }
        }

        for change in action.changes.reversed() {
            guard let e = EmployeeLookup.byID(change.employeeID, in: context) else { continue }
            if !RFIDTag.isPlaceholder(change.before),
               let holder = EmployeeLookup.byRFID(change.before, in: context), holder.id != e.id {
                fail("Can't fully undo — badge \(change.before) now belongs to \(holder.displayName).", nil)
                return
            }
            e.rfidTag = change.before
            e.markDirty()
            do {
                try context.save()
            } catch {
                context.rollback()
                fail("Couldn't save the undo.", error)
                return
            }
        }

        log[0].undone = true
        for change in action.changes {
            if RFIDTag.isPlaceholder(change.before) { badgedThisSession.remove(change.employeeID) }
        }
        selectedID = action.employeeID
        scrollRequest &+= 1
        Feedback.success()
        report(.info, "Undone: \(action.summary)", detail: "Previous badges restored.")
    }

    // MARK: - Hold / repeat housekeeping

    func dismissHold() {
        clearHold()
        Feedback.tap()
    }

    func cancelRepeat() {
        clearRepeat()
        Feedback.tap()
    }

    private func clearHold() {
        held = nil
        holdTask?.cancel()
        holdTask = nil
    }

    private func clearRepeat() {
        pendingRepeat = nil
        repeatTask?.cancel()
        repeatTask = nil
    }

    private func scheduleHoldExpiry(for tag: String) {
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.holdLifetime)
            guard let self, !Task.isCancelled, self.held?.tag == tag else { return }
            self.held = nil
            self.report(.info, "Released held badge \(tag)", detail: "Nobody was picked within a minute. Scan it again when ready.")
        }
    }

    private func scheduleRepeatExpiry(for tag: String) {
        repeatTask?.cancel()
        repeatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.repeatLifetime)
            guard let self, !Task.isCancelled, self.pendingRepeat?.tag == tag else { return }
            self.pendingRepeat = nil
            self.report(.info, "Gave up waiting for the second read", detail: "Nothing assigned. Scan the badge again.")
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func record(_ kind: ActionKind, for employee: Employee, summary: String, changes: [BadgeChange]) -> LoggedAction {
        let action = LoggedAction(kind: kind, date: .now, employeeID: employee.id,
                                  employeeName: employee.displayName, summary: summary, changes: changes)
        log.insert(action, at: 0)
        if log.count > Self.logLimit { log.removeLast(log.count - Self.logLimit) }
        return action
    }

    /// After an assignment: in "Go down the list" the next person still
    /// needing a badge becomes the target; in "Pick each time" nobody is.
    private func advance(after employee: Employee, context: ModelContext) {
        switch pacing {
        case .pickEachTime:
            selectedID = nil
        case .downTheList:
            selectedID = Self.nextNeedingBadge(after: employee, context: context)?.id
            scrollRequest &+= 1
        }
    }

    static func nextNeedingBadge(after employee: Employee, context: ModelContext) -> Employee? {
        let all = (try? context.fetch(FetchDescriptor<Employee>())) ?? []
        let queue = all
            .filter { $0.isActive && $0.isPendingOnboarding && $0.id != employee.id }
            .sorted { BadgeStationSort.precedes($0, $1) }
        return queue.first { BadgeStationSort.precedes(employee, $0) } ?? queue.first
    }

    private func report(_ style: Outcome.Style, _ title: String, detail: String?) {
        outcome = Outcome(style: style, title: title, detail: detail)
    }

    private func fail(_ message: String, _ error: Error?) {
        Feedback.error()
        outcome = Outcome(style: .error, title: message, detail: error?.localizedDescription)
    }
}

/// Roster order used everywhere in Badge Station: first name, then last
/// name, ignoring case and accents the way people expect.
enum BadgeStationSort {
    static func precedes(_ a: Employee, _ b: Employee) -> Bool {
        let f = a.firstName.localizedStandardCompare(b.firstName)
        if f != .orderedSame { return f == .orderedAscending }
        let l = a.lastName.localizedStandardCompare(b.lastName)
        if l != .orderedSame { return l == .orderedAscending }
        return a.email < b.email
    }

    /// Section letter for the A–Z index: the first letter of the display
    /// name with accents folded ("Á" → "A"); anything else goes under "#".
    static func sectionLetter(for employee: Employee) -> String {
        let name = employee.displayName.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard let first = name.first, first.isLetter, first.isASCII else { return "#" }
        return String(first).uppercased()
    }
}
