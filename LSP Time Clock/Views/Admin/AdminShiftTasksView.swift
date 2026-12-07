import SwiftUI

/// Admin > Shift Tasks: the day's checklist that leads assign, the same
/// rows the website's admin portal shows. Everything it reads and every
/// rule lives in `ShiftTaskAdminModel`; this file and its siblings only
/// lay the model out. See the doc block at the top of
/// `ShiftTaskAdminModel.swift` and `docs/shift-checklist-admin-spec.md`.
struct AdminShiftTasksView: View {
    @Environment(SyncEngine.self) private var syncEngine
    @State private var model: ShiftTaskAdminModel?

    var body: some View {
        Group {
            if let model {
                ShiftTasksScreen(model: model)
            } else {
                Theme.backgroundGradient.ignoresSafeArea()
            }
        }
        .navigationTitle("Shift Tasks")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if model == nil { model = ShiftTaskAdminModel.make(syncEngine: syncEngine) }
        }
    }
}

/// The section's content once the model exists.
private struct ShiftTasksScreen: View {
    let model: ShiftTaskAdminModel

    @Environment(SyncEngine.self) private var syncEngine
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(ShiftAdmin.introLine)
                        .font(.system(size: 15, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .id(Self.topID)

                    ForEach(model.bannerLines, id: \.self) { line in
                        ShiftTaskBanner(icon: "testtube.2", text: line, tint: Theme.gold)
                    }
                    if let line = model.readOnlyLine {
                        ShiftTaskBanner(icon: "lock.fill", text: line, tint: Theme.tan)
                    }
                    if let notice = model.notice {
                        ShiftTaskNoticeView(notice: notice) { model.dismissNotice() }
                    }

                    content
                }
                .padding(24)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            // A save's result line sits at the top: bring it into view.
            .onChange(of: model.notice) { _, notice in
                guard notice != nil else { return }
                withAnimation { proxy.scrollTo(Self.topID, anchor: .top) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if showsWaitingBar {
                ShiftTaskWaitingBar(model: model)
            }
        }
        .toolbar {
            if let line = model.updatedLine {
                ToolbarItem(placement: .primaryAction) {
                    Text(line)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(model.isSaving)
            }
        }
        .sheet(isPresented: editorShown) {
            ShiftTaskEditorSheet(model: model)
        }
        .sheet(isPresented: smallConfirmationShown) {
            ShiftTaskConfirmationSheet(model: model)
        }
        .alert(model.discardPrompt ?? "", isPresented: discardShown) {
            Button("Discard", role: .destructive) {
                // At once, not in a Task: the alert's dismissal runs
                // `keepWaitingChanges()`, which would lose the target.
                if model.discardNow() {
                    Task { await model.loadShownWeek() }
                }
            }
            Button("Keep them", role: .cancel) {
                model.keepWaitingChanges()
            }
        }
        .task { await model.start() }
        .onAppear { AdminLeaveGuard.shared.attach(model) }
        .onDisappear {
            AdminLeaveGuard.shared.detach(model)
            model.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.appBecameActive() } }
        }
        .onChange(of: syncEngine.isOnline) { _, online in
            if online { Task { await model.connectionRestored() } }
        }
    }

    private static let topID = "shift-tasks-top"

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .loading:
            DashboardCard {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Loading the shift tasks")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            }
        case .message(let line, let action):
            DashboardCard {
                AdminEmptyState(
                    icon: action == .openCloudSync ? "icloud.slash" : "checklist",
                    title: line,
                    actionTitle: actionTitle(action),
                    action: action.map { action in { perform(action) } }
                )
            }
        case .cachedPlan(let plan):
            ShiftTaskCachedPlanCard(plan: plan, heading: model.dayHeading)
        case .list:
            ShiftTaskTabBar(model: model)
            switch model.tab {
            case .byDay:
                ShiftTaskWeekStrip(model: model)
                ShiftTaskDayCard(model: model)
                if model.isDayLoaded && !model.isPastDay && !model.library.isEmpty {
                    ShiftTaskLibraryCard(model: model)
                }
            case .repeating:
                ShiftTaskRepeatingList(model: model)
            case .recentChanges:
                ShiftTaskRecentChangesList(model: model)
            }
        }
    }

    private func actionTitle(_ action: ShiftTaskAdminModel.ScreenAction?) -> String? {
        switch action {
        case .openCloudSync: "Open Cloud Sync"
        case .tryAgain: "Try again"
        case nil: nil
        }
    }

    private func perform(_ action: ShiftTaskAdminModel.ScreenAction) {
        switch action {
        case .openCloudSync: coordinator.adminSection = .sync
        case .tryAgain: Task { await model.tryAgain() }
        }
    }

    // MARK: Sheets and prompts

    private var showsWaitingBar: Bool {
        model.screen == .list && model.tab == .byDay && model.hasWaitingChanges && model.canEditDay
    }

    private var editorShown: Binding<Bool> {
        Binding(
            get: { model.editor != nil },
            set: { if !$0 { model.closeEditor() } }
        )
    }

    /// The confirmation's own small sheet: collected ticks and one-tap
    /// actions. An editor's confirmation is the editor sheet's second page.
    private var smallConfirmationShown: Binding<Bool> {
        Binding(
            get: { model.editor == nil && model.confirmation != nil && model.confirmation?.origin != .editor },
            set: { if !$0 { model.closeConfirmation() } }
        )
    }

    /// Closing the alert keeps the ticks, one turn later, so that a
    /// Discard tapped in the same turn has already taken its target.
    private var discardShown: Binding<Bool> {
        Binding(
            get: { model.discardPrompt != nil },
            set: { shown in
                guard !shown else { return }
                Task { @MainActor in model.keepWaitingChanges() }
            }
        )
    }
}

// MARK: - Leaving the section

/// Lets Shift Tasks ask "Discard 3 changes that are not saved?" before the
/// admin area moves away from it (another section in the sidebar, Lock,
/// Badge Station). The dashboard sends those moves through `leave(_:)`.
/// A move that cannot ask (the app going to the background) drops the
/// ticks with the screen.
@MainActor
final class AdminLeaveGuard {
    static let shared = AdminLeaveGuard()

    private weak var model: ShiftTaskAdminModel?

    func attach(_ model: ShiftTaskAdminModel) { self.model = model }

    func detach(_ model: ShiftTaskAdminModel) {
        if self.model === model { self.model = nil }
    }

    /// Runs `go` now, or, with ticks waiting on Shift Tasks, asks first and
    /// runs it only if the lead taps Discard. `asks` false (picking the
    /// section already shown) never asks.
    func leave(asks: Bool = true, _ go: @escaping @MainActor () -> Void) {
        if asks, let model, model.asksBeforeLeaving(go) { return }
        go()
    }
}

// MARK: - Tabs

/// "By day", "Repeating tasks (n)" and "Recent changes", 44 pt tall.
private struct ShiftTaskTabBar: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        HStack(spacing: 4) {
            tab(.byDay, "By day")
            tab(.repeating, model.repeatingTabTitle)
            tab(.recentChanges, "Recent changes")
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.surfaceSubtle)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Theme.surfaceStroke, lineWidth: 1)
                )
        )
    }

    private func tab(_ value: ShiftTaskAdminModel.Tab, _ title: String) -> some View {
        let selected = model.tab == value
        return Button {
            Task { await model.selectTab(value) }
        } label: {
            Text(title)
                .font(.system(size: 15, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selected ? Theme.surface : Color.clear)
                        .shadow(color: selected ? Theme.tan.opacity(0.25) : .clear, radius: 4, y: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AdminRowButtonStyle())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - Waiting ticks bar

/// "3 changes not saved yet", Discard and Review changes. Stays at the
/// bottom of the screen while ticks are waiting.
private struct ShiftTaskWaitingBar: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Theme.goldInk)
                .accessibilityHidden(true)
            Text(model.waitingLine ?? "")
                .font(.system(size: 16, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            ShiftTaskPillButton(title: "Discard") { model.discardWaitingChanges() }
            ShiftTaskPillButton(title: "Review changes", prominent: true) { model.reviewWaitingChanges() }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 1100 - 48)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Theme.goldInk.opacity(0.5), lineWidth: 1.5)
                )
                .shadow(color: Theme.tan.opacity(0.3), radius: 12, y: 4)
        )
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Cached plan (no list could be read)

/// Today's plan as the kiosk last saw it, read only.
private struct ShiftTaskCachedPlanCard: View {
    let plan: ShiftPlan
    let heading: String

    var body: some View {
        DashboardCard(heading) {
            Text(ShiftAdmin.countLine(plan.assigned.count))
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textMuted)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(plan.assigned) { task in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: title(task))
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: facts(task))
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.vertical, 8)
                    Divider()
                }
            }
        }
    }

    private func title(_ task: ShiftTask) -> String {
        let room = task.part == "cleaning" ? task.groupTitle?.trimmingCharacters(in: .whitespaces) ?? "" : ""
        return room.isEmpty ? task.text : "\(task.text) · \(room)"
    }

    private func facts(_ task: ShiftTask) -> String {
        [ShiftTasks.displayTime(task.time) ?? "", ShiftAdmin.whoLabel(task.when), task.note ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

// MARK: - Shared pieces

/// A banner line with an icon: the demo and test slug banners, and the
/// read-only line.
struct ShiftTaskBanner: View {
    let icon: String
    let text: String
    var tint: Color = Theme.gold

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Theme.goldInk)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(tint.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(tint.opacity(0.6), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .combine)
    }
}

/// The short line after a save or a refusal, with a close button.
struct ShiftTaskNoticeView: View {
    let notice: ShiftTaskAdminModel.Notice
    let dismiss: () -> Void

    private var tint: Color {
        switch notice.kind {
        case .saved: Theme.success
        case .problem: Theme.danger
        case .info: Theme.tan
        }
    }

    private var icon: String {
        switch notice.kind {
        case .saved: "checkmark.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(notice.kind == .info ? Theme.goldInk : tint)
                .accessibilityHidden(true)
            Text(notice.text)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .adminHitTarget()
            }
            .buttonStyle(AdminRowButtonStyle())
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(tint.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(tint.opacity(0.5), lineWidth: 1)
                )
        )
    }
}

/// A 44 pt capsule button: plain (white, outlined) or prominent (gold).
struct ShiftTaskPillButton: View {
    let title: String
    var icon: String? = nil
    var prominent = false
    var destructive = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .bold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 15, weight: .heavy, design: .rounded))
            .foregroundStyle(destructive ? Theme.danger : Theme.text)
            .fixedSize()
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(
                Capsule()
                    .fill(prominent ? Theme.gold : Theme.surface)
                    .overlay(Capsule().stroke(prominent ? Color.clear : Theme.surfaceStroke, lineWidth: 1.5))
            )
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(AdminRowButtonStyle())
    }
}

/// A small uppercase heading inside a card ("Opening shift", "Skipped on").
struct ShiftTaskSmallHeading: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .tracking(1.2)
            .foregroundStyle(Theme.textFaint)
            .accessibilityAddTraits(.isHeader)
    }
}
