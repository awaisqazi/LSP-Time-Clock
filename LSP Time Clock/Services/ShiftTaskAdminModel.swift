import Foundation
import Observation

// MARK: - Shift Tasks editor: the screen's state
//
// For the views' author. Make one model per visit to the section with
// `ShiftTaskAdminModel.make(syncEngine:)` (it picks the DEBUG stand-in when
// launched with `-shiftTasksAdminDemo <mode>`), keep it in `@State`, call
// `start()` in `.task` and `stop()` in `.onDisappear`. Network intents are
// `async`: call them from `Task { await model.x() }` or a `.task`.
//
// What to read
// - `screen`: `.loading` (a spinner), `.list` (the week and the day; see
//   `canEdit` and `readOnlyLine`), `.cachedPlan(plan)` (no list could be read:
//   today's kiosk plan, read only, under `readOnlyLine`), `.message(line,
//   action)` (nothing to show: the line, plus "Open Cloud Sync" for
//   `.openCloudSync` or "Try again" for `.tryAgain`).
// - `readOnlyLine`: shown above the list when it cannot be changed now
//   (offline "as of 2:41 PM", "not switched on yet", `forbidden`). Nil when
//   editing works.
// - `bannerLines`: the demo banner and the test slug banner, always on top.
// - `updatedLine`: "Updated 2:41 PM" for the toolbar, next to Refresh.
// - `notice`: one short line after a save or a refusal (`kind` picks the
//   look: `.saved`, `.problem`, `.info`). `dismissNotice()` hides it.
// - Tabs: `tab`, `selectTab(_:)`, `repeatingTabTitle` ("Repeating tasks (4)").
// - By day: `weekLabel`, `dayCells`, `isThisWeek`, `selectedDate`,
//   `dayHeading`, `countLine`, `progressLine`, `isPastDay` (then show
//   `ShiftAdmin.pastDayLine` and no editing controls), `daySections` (rows
//   under "Opening shift", "Every shift", "Closing shift"), `canEditDay`.
// - Pick from the manual: `libraryParts` (parts, groups with "2 of 5",
//   All and None, task rows with their checkbox state, waiting mark,
//   "assigned 2 times", done line, Options, and the skipped line with Undo
//   and Remove every day), `waitingCount`, `waitingLine` ("3 changes not
//   saved yet"), `discardPrompt` (ask before leaving the day or week).
// - Repeating tab: `repeatingGroups`, `today`.
// - Recent changes: `historyRows`, `historyState`, `hasOlderHistory`,
//   `isLoadingOlderHistory`.
// - The editor sheet: `editor` (nil when closed) and its helpers
//   `editorProblems`, `canReviewEditorChange`, `editorWhoOptions`,
//   `editorRepeatChoices`, `editorFixedWhenLine`, `editorOnceHint`,
//   `editorTaskText`. `editor.notice` is the line at the top of the form
//   (for example after a `changed`).
// - The confirmation (page two of the editor sheet for edits, its own
//   small sheet for ticks and one-tap actions): `confirmation` (nil when
//   closed). Its `title`, `summary`, `warning`, `options` (large "Apply to"
//   buttons, none chosen), `sentence` (instead of the question), `note`,
//   `choice`, `canSave`, and `step`: `.review` (Save change and Go back),
//   `.waitingForScan(problem:)` (the badge page: `ShiftAdmin.scanTitle`,
//   `scanHint`, the reader state, Go back, and the problem line when a
//   badge was refused), `.checking` ("Checking badge"), `.saving(name:)`
//   ("Saving as NAME", spinner, buttons off). A save that finishes
//   closes the confirmation (and the editor) and leaves its result in
//   `notice`: done ("Saved as NAME. The admin portal shows it too.") or a
//   partial save ("3 of 6 tasks were assigned. ..."). The badge tag lives
//   only while one confirmation is open, and so does the last refused tag
//   (a badge left on the reader repeats its read; repeats within a few
//   seconds are ignored).
//
// What to call
// - Loading: `start()`, `stop()`, `refresh()` (the Refresh button),
//   `tryAgain()`, `appBecameActive()` (scene phase active),
//   `connectionRestored()` (when `syncEngine.isOnline` turns true).
// - Days: `selectDay(_:)`, `previousWeek()`, `nextWeek()`,
//   `backToThisWeek()`, `confirmDiscard()`, `keepWaitingChanges()`. The
//   alert's Discard button calls `discardNow()` (synchronous, so the
//   alert's dismissal cannot lose where to go) and then, when it answers
//   true, `loadShownWeek()`. `asksBeforeLeaving(_:)` is for leaving the
//   section (see `AdminLeaveGuard`).
// - Ticks: `toggleTask(_:)`, `setGroup(_:on:)`, `reviewWaitingChanges()`,
//   `discardWaitingChanges()`.
// - Editor: `openAddOwnTask()`, `openEdit(_:)` (a day row's Edit),
//   `openOptions(taskID:)`, `openRepeatingEdit(_:)`, `updateForm { $0.note = ... }`,
//   `setRepeat(_:)`, `toggleWeekday(_:)`, `reviewEditorChange()`,
//   `removeFromEditor()`, `closeEditor()`.
// - One-tap: `undoSkip(taskID:)`, `removeEveryDay(taskID:)`,
//   `bringBack(_:date:)`, `removeGoneTask(_:)`.
// - Confirmation: `chooseApply(_:)`, `saveChange()` (opens the badge step),
//   `badgeScanned(_:)` (every non-empty read of `HiddenRFIDField`),
//   `goBack()`, `closeConfirmation()`. DEBUG demo only:
//   `demoScanEditorBadge()` and `demoScanOtherBadge()` behind
//   `showsDemoBadgeButtons`.

@Observable
@MainActor
final class ShiftTaskAdminModel {

    // MARK: Types

    enum Tab: Hashable, CaseIterable {
        case byDay, repeating, recentChanges
    }

    enum Screen: Equatable {
        case loading
        case list
        case cachedPlan(ShiftPlan)
        case message(String, ScreenAction?)
    }

    enum ScreenAction: Equatable {
        case openCloudSync
        case tryAgain
    }

    struct Notice: Equatable {
        enum Kind: Equatable { case saved, problem, info }
        var kind: Kind
        var text: String
    }

    enum TickMark: Equatable {
        /// Will be added to the day.
        case add
        /// Will be taken off the day.
        case remove
    }

    struct WaitingMark: Equatable {
        var kind: TickMark
        /// For a removal: the rows it takes off, with the stamps seen.
        var stamps: [String: String] = [:]
    }

    enum HistoryState: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    struct EditorState: Equatable {
        enum Kind: Equatable { case add, edit }
        var kind: Kind
        /// The row as it was read (nil for a new task).
        var original: ShiftAssignment?
        var form: ShiftAssignmentForm
        /// D, the day it was opened from; nil from the Repeating tab.
        var date: String?
        /// The manual task, when it is one and still in the manual.
        var task: ShiftLibraryIndex.Entry?
        /// The line at the top of the form.
        var notice: String?
    }

    enum BadgeStep: Equatable {
        case review
        case waitingForScan(problem: String?)
        case checking
        case saving(name: String)
    }

    struct Confirmation: Equatable {
        enum Origin: Equatable { case editor, ticks, oneTap }
        var origin: Origin
        var action: ShiftLeadAction
        var plan: ShiftChangePlan
        var choice: ShiftApplyChoice?
        var step: BadgeStep = .review

        var title: String { ShiftAdmin.confirmTitle }
        var summary: [String] { plan.summary }
        var warning: String { ShiftAdmin.warningLine }
        var options: [ShiftApplyOption] { plan.options }
        var sentence: String? { plan.asksQuestion ? nil : plan.sentence }
        var note: String? { plan.note(for: choice) }
        var canSave: Bool { step == .review && !plan.calls(for: choice).isEmpty }
        /// False while a badge is checked or the change is saving.
        var buttonsEnabled: Bool {
            switch step {
            case .checking, .saving: return false
            default: return true
            }
        }
        /// The line of the badge step: the problem, "Checking badge" or
        /// "Saving as NAME".
        var stepLine: String? {
            switch step {
            case .review: return nil
            case .waitingForScan(let problem): return problem
            case .checking: return ShiftAdmin.checkingBadgeLine
            case .saving(let name): return ShiftAdmin.savingAsLine(name)
            }
        }
    }

    // MARK: Dependencies

    @ObservationIgnored let backend: any ShiftTaskAdminBackend
    @ObservationIgnored private let refreshKioskPlan: () async -> Void
    @ObservationIgnored private let cachedPlan: () -> ShiftPlan?
    @ObservationIgnored private let now: () -> Date
    let isDemo: Bool
    let slug: String

    // MARK: State

    private(set) var screen: Screen = .loading
    /// The read-only line from the last list read (offline, forbidden, and
    /// so on). A successful read clears it.
    private var loadLine: String?
    /// `editor_check` or a write answered "not switched on yet" (HTTP 404,
    /// `PGRST202`). A successful list read does not clear it, since the list
    /// functions can be there without the badge ones: only Refresh, Try
    /// again or a later successful `editor_check` do.
    private(set) var isEditingNotSwitchedOn = false
    private(set) var notice: Notice?
    private(set) var lastLoadedAt: Date?
    private(set) var tab: Tab = .byDay

    private(set) var today: String
    private(set) var selectedDate: String
    private(set) var weekDates: [String]
    /// The last list read; it covers `listWeek`.
    private(set) var list: ShiftAssignList?
    private(set) var listWeek: [String] = []
    private(set) var library: [ShiftLibraryGroup] = []
    @ObservationIgnored private(set) var libraryIndex = ShiftLibraryIndex()

    private(set) var marks: [String: WaitingMark] = [:]
    private(set) var marksDate: String = ""
    private(set) var discardPrompt: String?
    @ObservationIgnored private var discardTarget: DiscardTarget?

    /// Where Discard on the prompt goes: another day or week, or out of the
    /// section (`leave` runs the move the dashboard was asked for).
    private enum DiscardTarget {
        case day(String)
        case leave(@MainActor () -> Void)
    }

    private(set) var editor: EditorState?
    private(set) var confirmation: Confirmation?
    private(set) var isSaving = false
    /// The scanned tag, for the life of one confirmation only.
    @ObservationIgnored private var heldBadge: String?
    @ObservationIgnored private var confirmationToken = 0
    /// The last badge refused in this confirmation and when it was last
    /// read, so a badge left on the reader does not call `editor_check`
    /// again and again. Cleared with the confirmation; never logged.
    @ObservationIgnored private var refusedScan: (tag: String, seenAt: Date)?
    /// How long a repeat of the refused badge is ignored after its last read.
    static let repeatScanQuiet: TimeInterval = 3

    private(set) var historyEntries: [ShiftHistoryEntry] = []
    private(set) var historyState: HistoryState = .idle
    private(set) var hasOlderHistory = false
    private(set) var isLoadingOlderHistory = false

    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var loadSeq = 0
    @ObservationIgnored private var historySeq = 0

    init(backend: any ShiftTaskAdminBackend,
         isDemo: Bool = false,
         refreshKioskPlan: @escaping () async -> Void = {},
         cachedPlan: @escaping () -> ShiftPlan? = { nil },
         now: @escaping () -> Date = Date.init) {
        self.backend = backend
        self.isDemo = isDemo
        self.slug = backend.slug
        self.refreshKioskPlan = refreshKioskPlan
        self.cachedPlan = cachedPlan
        self.now = now
        let today = ShiftAdmin.today(now: now())
        self.today = today
        self.selectedDate = today
        self.weekDates = ShiftAdmin.weekOf(today)
    }

    /// The model for the app: the live backend on the sync engine's
    /// account, or in a DEBUG build launched with `-shiftTasksAdminDemo`,
    /// the in-memory stand-in.
    static func make(syncEngine: SyncEngine) -> ShiftTaskAdminModel {
        #if DEBUG
        if let mode = ShiftTaskAdminDemo.mode {
            let standIn = ShiftTaskAdminDemo.makeStandIn(mode: mode)
            standIn.demoDelay = .milliseconds(900)
            return ShiftTaskAdminModel(backend: standIn, isDemo: true)
        }
        #endif
        let backend = ShiftTaskAdminLiveBackend(
            api: syncEngine.api,
            isConfigured: { [weak syncEngine] in syncEngine?.isConfigured ?? false },
            isOnline: { [weak syncEngine] in syncEngine?.isOnline ?? false }
        )
        return ShiftTaskAdminModel(
            backend: backend,
            refreshKioskPlan: { [weak syncEngine] in await syncEngine?.refreshShiftPlan(timeout: 5) },
            cachedPlan: { [weak syncEngine] in syncEngine?.shiftPlan }
        )
    }

    // MARK: Simple reads

    var bannerLines: [String] {
        var out: [String] = []
        if isDemo { out.append(ShiftAdmin.demoLine) }
        if slug != SupabaseConfig.studioOpsSlug { out.append(ShiftAdmin.testSlugLine(slug)) }
        return out
    }

    var updatedLine: String? { lastLoadedAt.map(ShiftAdmin.updatedLine) }

    /// Shown above the list when it cannot be changed now (offline "as of
    /// 2:41 PM", "not switched on yet", `forbidden`). Nil when editing works.
    var readOnlyLine: String? {
        if case .message = screen { return nil }
        return loadLine ?? (isEditingNotSwitchedOn ? ShiftAdmin.notSwitchedOnLine : nil)
    }

    /// The list is shown and can be changed (offline, not switched on and
    /// refusals make it read only).
    var canEdit: Bool { screen == .list && readOnlyLine == nil && list != nil }

    var isDayLoaded: Bool { list != nil && listWeek.contains(selectedDate) }
    var isPastDay: Bool { selectedDate < today }
    var canEditDay: Bool { canEdit && isDayLoaded && !isPastDay }

    var dayItems: [ShiftDayItem] { isDayLoaded ? list?.days[selectedDate] ?? [] : [] }
    var assignments: [ShiftAssignment] { list?.assignments ?? [] }
    var coordinators: [ShiftCoordinator] { list?.coordinators ?? [] }

    var isThisWeek: Bool { weekDates.contains(today) }
    var weekLabel: String { ShiftAdmin.weekLabel(weekDates) }
    var dayHeading: String { ShiftAdmin.dayHeading(selectedDate, today: today) }
    var countLine: String { ShiftAdmin.countLine(dayItems.count) }
    var progressLine: String { ShiftAdmin.progressLine(dayItems, date: selectedDate, today: today) }

    /// Nothing is open or saving, so a background read may replace the list.
    var isIdle: Bool { !isBusy && discardPrompt == nil }

    /// An editor or confirmation is up, or a save is running: a read must
    /// not replace what the lead is looking at.
    var isBusy: Bool { editor != nil || confirmation != nil || isSaving }

    /// True while a badge tag is held. For the self-test.
    var holdsBadge: Bool { heldBadge != nil }
    var isRefreshTimerRunning: Bool { timer != nil }

    var showsDemoBadgeButtons: Bool { isDemo }

    func dismissNotice() { notice = nil }

    func selectTab(_ next: Tab) async {
        guard next != tab else { return }
        tab = next
        if next == .recentChanges { await loadHistory() }
    }

    // MARK: Loading and refreshing

    /// On open: loads the library and the week, and starts the 15 second
    /// refresh. Call `stop()` when the screen goes away.
    func start() async {
        startTimer()
        if list == nil { await load(includingLibrary: true) } else { await refreshIfIdle() }
    }

    /// Stops the refresh. Nothing keeps running after this.
    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// The Refresh button. It also lets the lead try "not switched on yet"
    /// once more.
    func refresh() async {
        isEditingNotSwitchedOn = false
        await load(includingLibrary: true)
        if tab == .recentChanges { await loadHistory() }
    }

    func tryAgain() async {
        isEditingNotSwitchedOn = false
        await load(includingLibrary: true)
    }
    func appBecameActive() async { await refreshIfIdle() }
    func connectionRestored() async { await refreshIfIdle() }

    /// The timer's and the foreground's read: only while no sheet is up
    /// and nothing is saving. The list only: Recent changes is read when
    /// its tab opens, on Refresh and after a save, so the timer never
    /// collapses "Show older".
    func refreshIfIdle() async {
        guard isIdle else { return }
        await load(includingLibrary: library.isEmpty)
    }

    private func startTimer() {
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { return }
                await self.refreshIfIdle()
            }
        }
    }

    /// Reads the library (when asked) and the shown week. A read that comes
    /// back while an editor or confirmation is up, or a save is running,
    /// changes nothing (`force` is the after-save read): the after-save read
    /// or the next timer tick catches up.
    private func load(includingLibrary: Bool, force: Bool = false) async {
        if list == nil, case .message = screen { screen = .loading }
        loadSeq += 1
        let seq = loadSeq
        let dates = weekDates
        do {
            if includingLibrary {
                let groups = try await backend.library()
                guard seq == loadSeq, force || !isBusy else { return }
                library = groups
                libraryIndex = ShiftLibraryIndex(groups)
            }
            let fresh = try await backend.list(from: dates.first ?? today, to: dates.last ?? today)
            guard seq == loadSeq, force || !isBusy else { return }
            adopt(fresh, week: dates)
        } catch {
            guard seq == loadSeq, force || !isBusy else { return }
            showLoadError(error as? ShiftAdminError ?? .unexpected(status: 0))
        }
    }

    /// A list read worked. "Not switched on yet" from a scan or a save
    /// stays (`isEditingNotSwitchedOn`).
    private func adopt(_ fresh: ShiftAssignList, week: [String]) {
        list = fresh
        listWeek = week
        today = fresh.today
        lastLoadedAt = now()
        screen = .list
        loadLine = nil
        reconcileMarks()
    }

    /// The spec's "cannot edit" states.
    private func showLoadError(_ error: ShiftAdminError) {
        switch error {
        case .notConfigured:
            loadLine = nil
            screen = .message(ShiftAdmin.needsCloudSyncLine, .openCloudSync)
        case .refused(.forbidden, _):
            showReadOnly(ShiftAdmin.forbiddenLine, fallback: .message(ShiftAdmin.forbiddenLine, nil))
        case .refused(.noManual, _):
            showReadOnly(ShiftAdmin.noManualLine, fallback: .message(ShiftAdmin.noManualLine, nil))
        case .noConnection, .cannotTellIfSaved:
            showReadOnly(ShiftAdmin.offlineLine(asOf: lastLoadedAt), cachedLine: ShiftAdmin.cachedPlanLine,
                         fallback: .message(ShiftAdmin.noConnectionLine, .tryAgain))
        case .notSwitchedOn:
            showReadOnly(ShiftAdmin.notSwitchedOnLine, cachedLine: ShiftAdmin.notSwitchedOnLine,
                         fallback: .message(ShiftAdmin.notSwitchedOnLine, .tryAgain))
        default:
            if list == nil { screen = .message(ShiftAdmin.couldNotLoadLine, .tryAgain) }
        }
    }

    /// With a list: keep it, read only, under `line`. Without one: today's
    /// cached kiosk plan when `cachedLine` is given and the plan is usable,
    /// else `fallback`.
    private func showReadOnly(_ line: String, cachedLine: String? = nil, fallback: Screen) {
        if list != nil {
            screen = .list
            loadLine = line
        } else if let cachedLine, selectedDate == today, let plan = cachedPlan(), ShiftTasks.isUsable(plan, now: now()) {
            screen = .cachedPlan(plan)
            loadLine = cachedLine
        } else {
            loadLine = nil
            screen = fallback
        }
    }

    /// Reads the list again after a save, whatever its outcome.
    func reloadAfterSave() async {
        await load(includingLibrary: false, force: true)
        if tab == .recentChanges { await loadHistory() }
    }

    // MARK: Recent changes

    /// The newest page. Only when the tab opens, on Refresh and after a
    /// save. A "Show older" still on its way is dropped (`historySeq`).
    func loadHistory() async {
        historySeq += 1
        let seq = historySeq
        if historyEntries.isEmpty { historyState = .loading }
        do {
            let entries = try await backend.history(limit: ShiftAdmin.historyPage, before: nil)
            guard seq == historySeq else { return }
            historyEntries = entries
            hasOlderHistory = entries.count >= ShiftAdmin.historyPage
            historyState = .loaded
        } catch {
            guard seq == historySeq else { return }
            if historyEntries.isEmpty { historyState = .failed(ShiftAdmin.historyFailedLine) }
        }
    }

    func showOlderHistory() async {
        guard !isLoadingOlderHistory, let oldest = historyEntries.map(\.id).min() else { return }
        isLoadingOlderHistory = true
        defer { isLoadingOlderHistory = false }
        let seq = historySeq
        do {
            let older = try await backend.history(limit: ShiftAdmin.historyPage, before: oldest)
            // The newest page was read again meanwhile: this page no
            // longer joins on.
            guard seq == historySeq else { return }
            historyEntries += older.filter { $0.id < oldest }
            hasOlderHistory = older.count >= ShiftAdmin.historyPage
        } catch {
            guard seq == historySeq else { return }
            notice = Notice(kind: .problem, text: ShiftAdmin.historyFailedLine)
        }
    }

    // MARK: Days and weeks

    func selectDay(_ date: String) async {
        guard date != selectedDate, ShiftAdmin.cleanDate(date) != nil else { return }
        if waitingCount > 0 {
            discardTarget = .day(date)
            discardPrompt = ShiftAdmin.discardQuestion(waitingCount)
            return
        }
        await move(to: date)
    }

    /// Leaving the section (another section in the sidebar, Lock, Badge
    /// Station). With ticks waiting it asks first and answers true; Discard
    /// then runs `leave`. With none it answers false and the caller leaves.
    func asksBeforeLeaving(_ leave: @escaping @MainActor () -> Void) -> Bool {
        guard waitingCount > 0 else { return false }
        discardTarget = .leave(leave)
        discardPrompt = ShiftAdmin.discardQuestion(waitingCount)
        return true
    }

    /// Previous and next keep the weekday.
    func previousWeek() async { await selectDay(ShiftAdmin.addDays(selectedDate, -7)) }
    func nextWeek() async { await selectDay(ShiftAdmin.addDays(selectedDate, 7)) }
    func backToThisWeek() async { await selectDay(today) }

    /// Discard on the prompt, then the move that was asked for.
    func confirmDiscard() async {
        if discardNow() { await loadShownWeek() }
    }

    /// The part of Discard that must happen at once, before the alert's
    /// dismissal can call `keepWaitingChanges()`: takes the target, drops
    /// the ticks, and moves to the day (or leaves the section). True when
    /// the new week still has to be read (`loadShownWeek()`).
    @discardableResult
    func discardNow() -> Bool {
        let target = discardTarget
        discardPrompt = nil
        discardTarget = nil
        discardWaitingChanges()
        switch target {
        case .day(let date): return moveNow(to: date)
        case .leave(let leave):
            leave()
            return false
        case nil: return false
        }
    }

    /// Reads the shown week when the last list does not cover it.
    func loadShownWeek() async {
        guard listWeek != weekDates else { return }
        await load(includingLibrary: library.isEmpty)
    }

    func keepWaitingChanges() {
        discardPrompt = nil
        discardTarget = nil
    }

    private func move(to date: String) async {
        if moveNow(to: date) { await load(includingLibrary: library.isEmpty) }
    }

    /// Shows the day; true when it is in another week, which must be read.
    private func moveNow(to date: String) -> Bool {
        selectedDate = date
        guard !weekDates.contains(date) else { return false }
        weekDates = ShiftAdmin.weekOf(date)
        return true
    }

    // MARK: Pick from the manual: the waiting ticks

    var waitingCount: Int { marks.count }
    var waitingLine: String? { marks.isEmpty ? nil : ShiftAdmin.unsavedLine(marks.count) }
    var hasWaitingChanges: Bool { !marks.isEmpty }

    /// Is the task ticked on the day, counting the waiting marks?
    func isChecked(_ taskID: String) -> Bool {
        switch marks[taskID]?.kind {
        case .add: return true
        case .remove: return false
        case nil: return ShiftAdmin.tickedOn(dayItems)[taskID] != nil
        }
    }

    /// A tick or an untick: marks the task as "will be added" or "will be
    /// removed", or takes the mark back off.
    func toggleTask(_ taskID: String) {
        guard canEditDay else { return }
        if marksDate != selectedDate { marks = [:] }
        marksDate = selectedDate
        if marks[taskID] != nil {
            marks[taskID] = nil
            return
        }
        if let items = ShiftAdmin.tickedOn(dayItems)[taskID] {
            marks[taskID] = WaitingMark(kind: .remove, stamps: stamps(of: items))
        } else {
            marks[taskID] = WaitingMark(kind: .add)
        }
    }

    /// All (on) or None (off) for one group.
    func setGroup(_ groupID: String, on: Bool) {
        guard canEditDay, let group = library.first(where: { $0.id == groupID }) else { return }
        for task in group.tasks where isChecked(task.id) != on {
            toggleTask(task.id)
        }
    }

    func discardWaitingChanges() {
        marks = [:]
    }

    /// Opens one confirmation for every waiting mark.
    func reviewWaitingChanges() {
        guard canEditDay, !marks.isEmpty, marksDate == selectedDate else { return }
        let order = library.flatMap { $0.tasks.map(\.id) }
        let adds = order.filter { marks[$0]?.kind == .add }
        let removes = order.filter { marks[$0]?.kind == .remove }
        open(.ticks(adds: adds, removes: removes), origin: .ticks, date: selectedDate)
    }

    private func stamps(of items: [ShiftDayItem]) -> [String: String] {
        var out: [String: String] = [:]
        for item in items { out[item.key] = list?.row(item.key)?.updatedAt ?? "" }
        return out
    }

    /// After a read: drops a waiting mark whose task changed in the portal
    /// meanwhile, and says so.
    private func reconcileMarks() {
        guard !marks.isEmpty, let items = list?.days[marksDate] else { return }
        let ticked = ShiftAdmin.tickedOn(items)
        var dropped = 0
        for (taskID, mark) in marks {
            let stale: Bool
            switch mark.kind {
            case .add: stale = ticked[taskID] != nil
            case .remove: stale = stamps(of: ticked[taskID] ?? []) != mark.stamps
            }
            if stale {
                marks[taskID] = nil
                dropped += 1
            }
        }
        if dropped > 0 { notice = Notice(kind: .info, text: ShiftAdmin.droppedMarksLine(dropped)) }
    }

    // MARK: The editor

    func openAddOwnTask() {
        guard canEditDay else { return }
        editor = EditorState(kind: .add, original: nil, form: ShiftAdmin.newForm(date: selectedDate),
                             date: selectedDate, task: nil, notice: nil)
    }

    /// A day row's Edit.
    func openEdit(_ assignmentID: String) {
        guard canEditDay, let row = list?.row(assignmentID) else { return }
        openEditor(on: row, date: selectedDate)
    }

    /// "Options" on a ticked manual task: its first row on the day.
    func openOptions(taskID: String) {
        guard let first = ShiftAdmin.tickedOn(dayItems)[taskID]?.first else { return }
        openEdit(first.key)
    }

    /// Edit in the Repeating tab: no day, so every change applies to every day it repeats.
    func openRepeatingEdit(_ assignmentID: String) {
        guard canEdit, let row = list?.row(assignmentID) else { return }
        openEditor(on: row, date: nil)
    }

    private func openEditor(on row: ShiftAssignment, date: String?, notice: String? = nil) {
        editor = EditorState(kind: .edit, original: row, form: ShiftAdmin.formFrom(row), date: date,
                             task: row.taskID.flatMap { libraryIndex[$0] }, notice: notice)
    }

    func updateForm(_ change: (inout ShiftAssignmentForm) -> Void) {
        guard var state = editor, confirmation == nil else { return }
        change(&state.form)
        editor = state
    }

    func setRepeat(_ repeats: ShiftRepeat) {
        guard let state = editor else { return }
        let form = ShiftAdmin.switchRepeat(state.form, to: repeats, date: state.date ?? today)
        updateForm { $0 = form }
    }

    func toggleWeekday(_ day: Int) {
        guard let state = editor else { return }
        let form = ShiftAdmin.toggleWeekday(state.form, day: day, on: !state.form.weekdays.contains(day))
        updateForm { $0 = form }
    }

    var editorProblems: ShiftFormProblems {
        editor.map { ShiftAdmin.formProblems($0.form) } ?? ShiftFormProblems()
    }

    /// "Review change" is on once something changed and nothing is wrong.
    var canReviewEditorChange: Bool {
        guard let state = editor, editorProblems.isEmpty, canEdit else { return false }
        guard let original = state.original else { return true }
        return ShiftAdmin.formToAssignment(state.form) != ShiftAdmin.draftFrom(original)
    }

    var editorWhoOptions: [(id: String, name: String)] {
        guard let state = editor else { return [] }
        return ShiftAdmin.whoOptions(coordinators, current: state.form.employeeID, currentName: state.original?.employeeName)
    }

    var editorRepeatChoices: [(value: ShiftRepeat, label: String)] {
        ShiftAdmin.repeatChoices(hasDay: editor?.date != nil)
    }

    /// Replaces "For" for a manual opening or closing task.
    var editorFixedWhenLine: String? { ShiftAdmin.fixedWhenLine(editor?.task?.part) }

    /// "Only on Monday, Dec 7." under "Just this day".
    var editorOnceHint: String? {
        guard let form = editor?.form, form.repeats == .once else { return nil }
        return ShiftAdmin.onceHint(form.onDate, today: today)
    }

    /// The fixed words of a manual task (nil for own words).
    var editorTaskText: String? {
        guard let state = editor, state.form.taskID != nil else { return nil }
        return state.task?.text ?? ShiftAdmin.goneTaskTitle
    }

    var editorCanRemove: Bool { editor?.kind == .edit && canEdit }

    func reviewEditorChange() {
        guard canReviewEditorChange, var state = editor else { return }
        let draft = ShiftAdmin.formToAssignment(state.form)
        let action: ShiftLeadAction = state.original.map { .edit(original: $0, draft: draft) } ?? .add(draft)
        state.notice = nil
        editor = state
        open(action, origin: .editor, date: state.date)
    }

    func removeFromEditor() {
        guard editorCanRemove, let original = editor?.original else { return }
        open(.remove(original), origin: .editor, date: editor?.date)
    }

    func closeEditor() {
        closeConfirmation()
        editor = nil
    }

    // MARK: One-tap actions

    /// "Undo" on a task skipped for the day.
    func undoSkip(taskID: String) {
        guard canEditDay else { return }
        let rows = ShiftAdmin.skippedOn(assignments, taskID: taskID, date: selectedDate)
        guard !rows.isEmpty else { return }
        open(.bringBack(rows, date: selectedDate), origin: .oneTap, date: selectedDate)
    }

    /// "Remove every day" on a task skipped for the day.
    func removeEveryDay(taskID: String) {
        guard canEditDay else { return }
        let rows = ShiftAdmin.skippedOn(assignments, taskID: taskID, date: selectedDate)
        guard !rows.isEmpty else { return }
        open(.removeEveryDay(rows), origin: .oneTap, date: selectedDate)
    }

    /// "Bring back Mon, Dec 7" in the Repeating tab.
    func bringBack(_ assignmentID: String, date: String) {
        guard canEdit, date >= today, let row = list?.row(assignmentID), row.skipDates.contains(date) else { return }
        open(.bringBack([row], date: date), origin: .oneTap, date: nil)
    }

    /// Remove on a task no longer in the manual (Repeating tab).
    func removeGoneTask(_ assignmentID: String) {
        guard canEdit, let row = list?.row(assignmentID) else { return }
        open(.removeEveryDay([row]), origin: .oneTap, date: nil)
    }

    // MARK: The confirmation and the badge step

    private func open(_ action: ShiftLeadAction, origin: Confirmation.Origin, date: String?) {
        let context = ShiftPlanContext(
            date: date, today: today,
            items: date.flatMap { list?.days[$0] } ?? [],
            assignments: assignments, library: libraryIndex, coordinators: coordinators
        )
        closeConfirmation()
        confirmation = Confirmation(origin: origin, action: action, plan: ShiftAdmin.plan(action, context: context))
    }

    func chooseApply(_ choice: ShiftApplyChoice) {
        guard var current = confirmation, current.step == .review,
              current.options.contains(where: { $0.choice == choice }) else { return }
        current.choice = choice
        confirmation = current
    }

    /// "Save change": opens the badge step. Nothing is written yet.
    func saveChange() {
        guard var current = confirmation, current.canSave else { return }
        current.step = .waitingForScan(problem: nil)
        confirmation = current
    }

    /// "Go back": from the badge step to the review, from the review to the
    /// editor (or closed, for ticks and one-tap actions).
    func goBack() {
        guard var current = confirmation, current.buttonsEnabled else { return }
        if case .waitingForScan = current.step {
            heldBadge = nil
            current.step = .review
            confirmation = current
        } else {
            closeConfirmation()
        }
    }

    /// Closes the confirmation for any reason. The badge goes with it.
    func closeConfirmation() {
        confirmationToken += 1
        heldBadge = nil
        refusedScan = nil
        confirmation = nil
    }

    /// A read of the badge reader. Empty reads are ignored. The badge is
    /// checked at once (`editor_check`), then the change goes out with it.
    func badgeScanned(_ raw: String) async {
        guard let current = confirmation, case .waitingForScan = current.step else { return }
        let tag = RFIDTag.normalize(raw)
        guard !tag.isEmpty, !isRepeatOfRefusedScan(tag) else { return }
        let token = confirmationToken
        setStep(.checking)
        do {
            let editor = try await backend.checkEditor(badge: tag)
            guard token == confirmationToken else { return }
            isEditingNotSwitchedOn = false
            heldBadge = tag
            await save(as: editor, token: token)
        } catch {
            guard token == confirmationToken else { return }
            heldBadge = nil
            let error = error as? ShiftAdminError ?? .unexpected(status: 0)
            if error.reason?.isBadgeRefusal == true { rememberRefused(tag) }
            switch error {
            case .notSwitchedOn:
                closeEditor()
                isEditingNotSwitchedOn = true
                notice = Notice(kind: .problem, text: ShiftAdmin.notSwitchedOnLine)
            case .notConfigured:
                closeEditor()
                notice = Notice(kind: .problem, text: ShiftAdmin.needsCloudSyncLine)
            default:
                setStep(.waitingForScan(problem: Self.scanProblem(error)))
            }
        }
    }

    /// A badge left on the reader repeats its read. A read of the badge
    /// last refused in this confirmation is ignored until it has not been
    /// seen for `repeatScanQuiet` seconds; each repeat pushes that time on.
    private func isRepeatOfRefusedScan(_ tag: String) -> Bool {
        guard let last = refusedScan, last.tag == tag else { return false }
        let at = now()
        refusedScan = (tag, at)
        return at.timeIntervalSince(last.seenAt) < Self.repeatScanQuiet
    }

    private func rememberRefused(_ tag: String) {
        refusedScan = (tag, now())
    }

    private static func scanProblem(_ error: ShiftAdminError) -> String {
        switch error {
        case .noConnection, .cannotTellIfSaved: return ShiftAdmin.badgeNoConnectionLine
        case .refused(.forbidden, _): return ShiftAdmin.forbiddenLine
        case .refused(let reason, _) where reason.isBadgeRefusal: return ShiftAdmin.notEditorLine
        default: return "The badge could not be checked. Try again."
        }
    }

    private func setStep(_ step: BadgeStep) {
        guard var current = confirmation else { return }
        current.step = step
        confirmation = current
    }

    /// Sends every call of the confirmation with the held badge, in order,
    /// and stops at the first failure.
    private func save(as editor: ShiftEditorIdentity, token: Int) async {
        guard let current = confirmation, let badge = heldBadge else { return }
        let calls = current.plan.calls(for: current.choice)
        setStep(.saving(name: editor.name))
        isSaving = true
        var saved = 0
        var failure = await removeCheck(calls, plan: current.plan)
        if failure == nil {
            for call in calls {
                do {
                    try await backend.perform(call, badge: badge)
                    saved += 1
                } catch {
                    failure = error as? ShiftAdminError ?? .unexpected(status: 0)
                    break
                }
            }
        }
        isSaving = false
        finish(current, editor: editor, saved: saved, total: calls.count, failure: failure, token: token)
        if saved > 0 { await refreshKioskPlan() }
        await reloadAfterSave()
    }

    /// A remove takes no stamp on the server, so the list is read again
    /// first: a row whose `updated_at` moved since the lead saw it is
    /// treated as `changed`, a row gone as `not-found`.
    private func removeCheck(_ calls: [ShiftBackendCall], plan: ShiftChangePlan) async -> ShiftAdminError? {
        let deletes = calls.compactMap { call -> String? in
            if case .delete(let id) = call { return id }
            return nil
        }
        guard !deletes.isEmpty else { return nil }
        do {
            let fresh = try await backend.list(from: weekDates.first ?? today, to: weekDates.last ?? today)
            loadSeq += 1
            adopt(fresh, week: weekDates)
            for id in deletes {
                guard let row = fresh.row(id) else { return .refused(.notFound, latest: nil) }
                if (row.updatedAt ?? "") != (plan.deleteStamps[id] ?? "") { return .refused(.changed, latest: row) }
            }
            return nil
        } catch {
            return error as? ShiftAdminError ?? .unexpected(status: 0)
        }
    }

    private func finish(_ current: Confirmation, editor identity: ShiftEditorIdentity, saved: Int, total: Int,
                        failure: ShiftAdminError?, token: Int) {
        guard let failure else {
            closeEditor()
            if current.origin == .ticks { marks = [:] }
            notice = Notice(kind: .saved, text: ShiftAdmin.savedLine(identity.name))
            return
        }
        if saved > 0 {
            closeEditor()
            marks = [:]
            // A dropped connection may have saved the call it dropped on,
            // so only "at least" is true; a refusal the server answered is exact.
            let line = failure == .cannotTellIfSaved
                ? ShiftAdmin.partialDroppedLine(saved: saved, total: total)
                : ShiftAdmin.partialLine(saved: saved, total: total, assigning: current.plan.isAssigning(current.choice),
                                         badgeRemoved: failure.reason?.isBadgeRefusal == true)
            notice = Notice(kind: .problem, text: line)
            return
        }
        switch failure {
        case .refused(let reason, _) where reason.isBadgeRefusal:
            // Nothing was written: the step stays up for another badge.
            if let heldBadge, token == confirmationToken { rememberRefused(heldBadge) }
            heldBadge = nil
            if token == confirmationToken { setStep(.waitingForScan(problem: ShiftAdmin.notEditorLine)) }
        case .refused(.changed, let latest):
            closeConfirmation()
            if current.origin == .editor, let latest, self.editor != nil {
                openEditor(on: latest, date: self.editor?.date, notice: ShiftAdmin.changedEditorLine)
            } else {
                editor = nil
                notice = Notice(kind: .problem, text: ShiftAdmin.changedOneTapLine)
            }
        case .refused(.notFound, _):
            closeEditor()
            notice = Notice(kind: .problem, text: ShiftAdmin.notFoundLine)
        case .cannotTellIfSaved:
            closeEditor()
            notice = Notice(kind: .problem, text: ShiftAdmin.droppedLine)
        case .notSwitchedOn:
            closeEditor()
            isEditingNotSwitchedOn = true
            notice = Notice(kind: .problem, text: ShiftAdmin.notSwitchedOnLine)
        case .refused(.forbidden, _), .notConfigured:
            closeEditor()
            notice = Notice(kind: .problem, text: failure == .notConfigured ? ShiftAdmin.needsCloudSyncLine : ShiftAdmin.forbiddenLine)
        default:
            // Nothing was saved; the editor stays open with the reason.
            let line: String
            switch failure {
            case .noConnection: line = ShiftAdmin.noConnectionSaveLine
            case .unexpected(status: 429): line = ShiftAdmin.busySaveLine
            case .refused(let reason, _): line = ShiftAdmin.refusalLine(reason)
            default: line = ShiftAdmin.unexpectedSaveLine
            }
            closeConfirmation()
            if var state = self.editor {
                state.notice = line
                self.editor = state
            }
            notice = Notice(kind: .problem, text: line)
        }
    }
}
