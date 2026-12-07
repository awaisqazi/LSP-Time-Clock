import SwiftUI
import SwiftData

/// "Is this you?" — identity, the questions for this punch, and Confirm.
///
/// Layout by `LayoutMode`:
/// * landscape – identity (photo, greeting, name, status) on the left;
///   announcements and questions scroll on the right above a pinned footer,
///   so Confirm is always visible without scrolling.
/// * portrait / compact – one scrolling column above the same pinned footer.
///
/// Every answer lives in this view's own `@State`, above the layout switch,
/// so rotating never loses a choice.
struct VerificationView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(\.modelContext) private var modelContext
    @Environment(\.kioskTheme) private var theme

    /// Cached studio announcements. The whole table is a handful of rows,
    /// so it's cheaper to fetch them all and filter in Swift than to build
    /// a predicate for the optional personal-target column.
    @Query(sort: [SortDescriptor(\KioskMessage.sortOrder)])
    private var cachedMessages: [KioskMessage]

    /// Sign-offs saved on this iPad (mid-shift drafts included), laid over
    /// the plan so earlier saves show as done and read-only.
    @Query(sort: [SortDescriptor(\ShiftSignoff.signedAt)])
    private var localSignoffs: [ShiftSignoff]

    let employeeID: UUID
    let missedPunchFrom: Date?

    @State private var employee: Employee?
    /// Decoded once, off the main thread, at a size fit for the screen.
    @State private var photo: UIImage?

    // Clock-in inputs. `selectedShiftRole` is nil only while a "both"
    // profile is picking which side they are working today; profiles that
    // can only ever work one side pre-fill it on appear.
    @State private var selectedShiftRole: ShiftRole?
    @State private var scheduledClasses: Int = 0

    // Clock-out inputs. Cached pointer to the active shift so we can read
    // its `shiftRole` / `scheduledClasses` to decide which questions to
    // ask, and an answer slot per class for the no-shows survey.
    @State private var openLog: PunchLog?
    @State private var classSurvey: [Bool?] = []

    /// Coordinator clock-out: answers on the shift-tasks card. Latched
    /// visible the first time it has a task to show, so switching a toggle
    /// off can never make the card (and the toggle) vanish mid-screen.
    @State private var shiftTasks = ShiftTasksForm()
    @State private var showsShiftTasks = false
    /// The one "tasks left, no note" check before clocking out.
    @State private var isAskingAboutOpenTasks = false
    @State private var leavesTasksOpen = false

    /// Guards against a double tap on Confirm writing two punches.
    @State private var isSaving = false

    /// Treat a missed punch as a brand-new clock-in: the prior shift is
    /// going to be force-closed in `confirm()`, and the kiosk should ask
    /// the role/classes questions for the *new* shift.
    private var isClockIn: Bool {
        guard let employee else { return true }
        if missedPunchFrom != nil { return true }
        return !employee.isCurrentlyClockedIn
    }

    private var action: String {
        guard employee != nil else { return "…" }
        return isClockIn ? "clock in" : "clock out"
    }

    /// Effective role for the screen. During clock-in this is whatever the
    /// user has picked (or had auto-picked); during clock-out this is the
    /// role baked into the open shift, regardless of their profile (a
    /// "both" employee may have clocked in as a coordinator yesterday).
    private var effectiveShiftRole: ShiftRole? {
        if isClockIn { return selectedShiftRole }
        return openLog?.shiftRole
    }

    /// Announcements this specific person should see on this specific
    /// punch. Recomputed on every render, so a "both" employee tapping
    /// Instructor immediately reveals the instructor-only notices.
    private var applicableMessages: [KioskMessage] {
        guard let employee else { return [] }
        let now = Date()
        return cachedMessages
            .filter { $0.applies(to: employee, shiftRole: effectiveShiftRole, on: now) }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    /// Message ids this employee has already acknowledged on some earlier
    /// punch. Loaded once per screen — acknowledgement can't change mid-
    /// screen except via this screen's own Confirm.
    @State private var acknowledgedMessageIDs: Set<UUID> = []

    /// The on-screen announcements that still need this person's explicit
    /// tick. While non-empty: the acknowledgement checkbox is shown, the
    /// Confirm button is locked behind it, and the kiosk's 30-second
    /// auto-reset is suspended so reading can't be raced against a clock.
    private var messagesToAcknowledge: [KioskMessage] {
        applicableMessages.filter { !acknowledgedMessageIDs.contains($0.id) }
    }

    /// The acknowledgement checkbox state. Deliberately NOT reset when a
    /// role pick reveals additional messages — the newly revealed card is
    /// on screen above a box the user has already read once, and re-
    /// unticking it mid-flow reads as the kiosk being broken.
    @State private var hasTickedAcknowledgement = false

    /// Why Confirm is disabled, in plain words; nil when it's enabled.
    private var confirmBlocker: String? {
        // A fresh announcement locks the punch behind its checkbox.
        if !messagesToAcknowledge.isEmpty && !hasTickedAcknowledgement {
            return messagesToAcknowledge.count > 1
                ? "Tick the box to confirm you've read the announcements."
                : "Tick the box to confirm you've read the announcement."
        }
        if isClockIn {
            // "Both" employees must pick a side before confirming. The
            // scheduled-classes picker has a default of 1, which is a
            // valid answer, so it never blocks confirmation.
            return selectedShiftRole == nil ? "Choose Instructor or Coordinator to continue." : nil
        }
        // Clock-out: instructor shifts with scheduled classes need every
        // survey question answered before payroll can be computed.
        if effectiveShiftRole == .instructor && !classSurvey.isEmpty && !classSurvey.allSatisfy({ $0 != nil }) {
            return classSurvey.count == 1
                ? "Answer Yes or No about your class to continue."
                : "Answer Yes or No for each class to continue."
        }
        return nil
    }

    private var canConfirm: Bool { confirmBlocker == nil }

    /// Today's assigned tasks for the coordinator shift being closed, or nil
    /// when there's no usable plan (offline since yesterday, RPC missing…).
    private var shiftTasksBoard: ShiftTasksBoard? {
        shiftTasksBoard(opened: shiftTasks.part.opened, closing: shiftTasks.part.closing)
    }

    private func shiftTasksBoard(opened: Bool, closing: Bool) -> ShiftTasksBoard? {
        guard let openLog, let plan = usableShiftPlan(for: openLog) else { return nil }
        let punchID = openLog.id
        // The local draft's ticks can be taken back here like the run's.
        let draftKeys = localSignoffs.first { $0.punchID == punchID && !$0.isFinal }?.doneKeys ?? []
        return ShiftTasksBoard(plan: plan, punchID: punchID, employeeID: openLog.employee?.id,
                               opened: opened, closing: closing, draftKeys: draftKeys)
    }

    /// Today's plan when it applies to `openLog`: a coordinator clock-out
    /// whose shift began on the plan's Chicago day. A shift that began
    /// yesterday (clock-out after midnight) never gets today's plan.
    private func usableShiftPlan(for openLog: PunchLog) -> ShiftPlan? {
        guard !isClockIn, openLog.shiftRole == .coordinator,
              let plan = syncEngine.shiftPlan, ShiftTasks.isUsable(plan),
              ShiftTasks.planMatchesPunch(plan, clockIn: openLog.clockInTime) else { return nil }
        return ShiftTasks.overlay(plan, signoffs: localSignoffs)
    }

    /// The board while its card is on screen. Deliberately never part of
    /// `confirmBlocker`: tasks left open must not stop a clock-out.
    private var visibleShiftTasks: ShiftTasksBoard? {
        showsShiftTasks ? shiftTasksBoard : nil
    }

    var body: some View {
        ZStack {
            KioskBackground()

            if let employee {
                LayoutModeReader { mode, size in
                    switch mode {
                    case .landscape:
                        HStack(spacing: 0) {
                            ScrollView {
                                identity(for: employee, mode: mode)
                                    .padding(.horizontal, 40)
                                    .padding(.vertical, 32)
                                    .frame(minHeight: size.height)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(width: size.width * 0.4)

                            Rectangle()
                                .fill(theme.palette.surfaceStroke)
                                .frame(width: 1)
                                .padding(.vertical, 40)

                            VStack(spacing: 0) {
                                ScrollView {
                                    questions(for: employee, mode: mode)
                                        .padding(.horizontal, 40)
                                        .padding(.vertical, 32)
                                        .frame(maxWidth: .infinity)
                                }
                                .scrollBounceBehavior(.basedOnSize)
                                footer(mode: mode)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    case .portrait, .compact:
                        VStack(spacing: 0) {
                            ScrollView {
                                VStack(spacing: mode == .compact ? 18 : 26) {
                                    identity(for: employee, mode: mode)
                                    questions(for: employee, mode: mode)
                                }
                                .padding(.horizontal, mode == .compact ? 20 : 48)
                                .padding(.vertical, mode == .compact ? 16 : 32)
                                // Short content (no questions) sits centred in
                                // the space above the footer rather than
                                // hugging the top.
                                .frame(maxWidth: .infinity, minHeight: max(0, size.height - 230))
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            footer(mode: mode)
                        }
                    }
                }
            } else {
                ProgressView().tint(theme.palette.text)
            }
        }
        .simultaneousGesture(TapGesture().onEnded { coordinator.userActivity() })
        .onAppear(perform: loadEmployee)
        .task(id: employee?.photoFileName) {
            guard let name = employee?.photoFileName, !name.isEmpty else { return }
            photo = await PhotoStorage.loadThumbnail(fileName: name, maxPixel: 600)
        }
        // Suspend the kiosk auto-reset exactly while an unacknowledged
        // announcement is on screen; `messagesToAcknowledge` can change
        // mid-screen when a "both" employee's role pick reveals a
        // role-targeted notice.
        .onChange(of: messagesToAcknowledge.map(\.id), initial: true) { _, pending in
            coordinator.setRequiresAcknowledgement(!pending.isEmpty)
        }
        // Best-effort plan refresh for a coordinator clocking out; the
        // cached plan is on screen meanwhile and stays if this fails.
        .task(id: openLog?.id) {
            guard !isClockIn, openLog?.shiftRole == .coordinator else { return }
            await syncEngine.refreshShiftPlan(timeout: 2)
        }
        .onChange(of: syncEngine.shiftPlan) { _, _ in prepareShiftTasks() }
        // Working through the task list gets minutes, not 30 seconds.
        .onChange(of: showsShiftTasks) { _, showing in
            coordinator.setShowingShiftTasks(showing)
        }
        .alert("Clock out with tasks left?", isPresented: $isAskingAboutOpenTasks) {
            Button("Go back", role: .cancel) { coordinator.userActivity() }
            Button("Clock out anyway") {
                leavesTasksOpen = true
                confirm()
            }
        } message: {
            Text(openTasksMessage)
        }
        .onDisappear {
            coordinator.setRequiresAcknowledgement(false)
            coordinator.setShowingShiftTasks(false)
        }
    }

    // MARK: - Identity

    private func identity(for employee: Employee, mode: LayoutMode) -> some View {
        let compact = mode == .compact
        let photoSize: CGFloat = compact ? 140 : (mode == .landscape ? 200 : 210)
        let nameSize: CGFloat = compact ? 30 : (mode == .landscape ? 40 : 44)
        let p = theme.palette

        return VStack(spacing: compact ? 14 : 20) {
            photoView(size: photoSize)

            VStack(spacing: 8) {
                Text(greeting(for: employee))
                    .font(theme.type.title(compact ? 17 : 21))
                    .foregroundStyle(p.accentText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                // Up to two lines: long, double-barrelled names wrap
                // rather than shrinking to nothing.
                Text(employee.fullName)
                    .font(theme.type.display(nameSize))
                    .tracking(theme.type.displayTracking(nameSize))
                    .foregroundStyle(p.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                Text(statusLine(for: employee))
                    .font(theme.type.body(compact ? 15 : 18))
                    .foregroundStyle(p.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let missed = missedPunchFrom {
                missedPunchAlert(date: missed, compact: compact)
            }
        }
        .frame(maxWidth: 560)
    }

    private func photoView(size: CGFloat) -> some View {
        let p = theme.palette
        return ZStack {
            Circle()
                .fill(p.primaryFill)
                .frame(width: size + 14, height: size + 14)

            if let photo {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Circle()
                    .fill(p.surface)
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: "person.fill")
                            .font(.system(size: size * 0.42))
                            .foregroundStyle(p.textFaint)
                    )
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Questions

    @ViewBuilder
    private func questions(for employee: Employee, mode: LayoutMode) -> some View {
        let compact = mode == .compact
        VStack(spacing: compact ? 16 : 22) {
            // Studio announcements sit above the questions: they're context
            // the employee may need *before* answering (e.g. "3rd class is
            // cancelled today").
            ForEach(applicableMessages) { message in
                AnnouncementCard(message: message)
            }

            // Fresh announcements must be explicitly ticked off before the
            // punch can be confirmed. Already-acknowledged ones render
            // above purely as reference and never gate again.
            if !messagesToAcknowledge.isEmpty {
                acknowledgementRow
            }

            // Conditional question cards (clock-in side).
            if isClockIn {
                if employee.profileRole == .both {
                    shiftRoleChooser(compact: compact)
                }
                if effectiveShiftRole == .instructor {
                    scheduledClassesPicker(compact: compact)
                }
            }

            // Conditional survey card (clock-out side).
            if !isClockIn,
               effectiveShiftRole == .instructor,
               !classSurvey.isEmpty {
                classSurveyCard(compact: compact)
            }

            // Coordinator clock-out: assigned shift tasks.
            if let board = visibleShiftTasks {
                ShiftTasksCard(board: board, form: $shiftTasks, punchID: openLog?.id) {
                    coordinator.userActivity()
                }
            }
        }
        .frame(maxWidth: 560)
    }

    /// Checkbox row gating the punch behind the announcement(s). The whole
    /// card is the hit target, kiosk-style.
    private var acknowledgementRow: some View {
        let p = theme.palette
        let label = messagesToAcknowledge.count > 1
            ? "I've read and acknowledge the announcements above"
            : "I've read and acknowledge the announcement above"
        return Button {
            Feedback.tap()
            hasTickedAcknowledgement.toggle()
            coordinator.userActivity()
        } label: {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: hasTickedAcknowledgement ? "checkmark.square.fill" : "square")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(hasTickedAcknowledgement ? p.checkOn : p.checkOff)
                    .accessibilityHidden(true)
                Text(label)
                    .font(theme.type.body(18, weight: .semibold))
                    .foregroundStyle(p.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(hasTickedAcknowledgement ? [.isToggle, .isSelected] : [.isToggle])
        .accessibilityValue(hasTickedAcknowledgement ? "Checked" : "Not checked")
    }

    private func questionTitle(_ text: String, compact: Bool) -> some View {
        Text(text)
            .font(theme.type.title(compact ? 17 : 19))
            .foregroundStyle(theme.palette.text)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shiftRoleChooser(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            questionTitle("Are you working as an instructor or a coordinator this shift?", compact: compact)
            HStack(spacing: 12) {
                roleButton(role: .instructor)
                roleButton(role: .coordinator)
            }
        }
        .card()
    }

    private func roleButton(role: ShiftRole) -> some View {
        ChoiceChip(
            label: role.displayName,
            systemImage: role == .instructor ? "figure.yoga" : "person.2.badge.gearshape",
            isSelected: selectedShiftRole == role,
            minHeight: 88
        ) {
            Feedback.tap()
            selectedShiftRole = role
            // Coordinator shifts never ask the classes question, so reset
            // any half-completed selection if the user flips back and forth.
            scheduledClasses = role == .coordinator ? 0 : 1
            coordinator.userActivity()
        }
    }

    private func scheduledClassesPicker(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            questionTitle("How many classes are you scheduled to teach today?", compact: compact)
            HStack(spacing: 12) {
                ForEach(1...3, id: \.self) { n in
                    ChoiceChip(
                        label: "\(n)",
                        isSelected: scheduledClasses == n,
                        minHeight: 60,
                        accessibilityHint: n == 1 ? "1 class" : "\(n) classes"
                    ) {
                        Feedback.tap()
                        scheduledClasses = n
                        coordinator.userActivity()
                    }
                }
            }
        }
        .card()
    }

    private func classSurveyCard(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            questionTitle(classSurvey.count == 1
                 ? "Did you teach your scheduled class?"
                 : "Did you teach each of your scheduled classes?", compact: compact)

            Text("If a class had no students, count it as \(Text("not taught").fontWeight(.heavy)).")
                .font(theme.type.body(compact ? 13 : 15))
                .foregroundStyle(theme.palette.textMuted)

            VStack(spacing: 12) {
                ForEach(classSurvey.indices, id: \.self) { idx in
                    surveyRow(index: idx, compact: compact)
                }
            }
        }
        .card()
    }

    private func surveyRow(index: Int, compact: Bool) -> some View {
        let label: String = classSurvey.count == 1
            ? "Your class"
            : "\(KioskFormatters.ordinal(index + 1)) class"
        let answer = classSurvey[index]

        return HStack(spacing: 12) {
            Text(label)
                .font(theme.type.body(compact ? 15 : 17, weight: .semibold))
                .foregroundStyle(theme.palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)

            HStack(spacing: 10) {
                ChoiceChip(label: "Yes", isSelected: answer == true, accessibilityHint: "Taught: \(label)") {
                    answerSurvey(index, true)
                }
                .frame(width: compact ? 80 : 104)
                ChoiceChip(label: "No", isSelected: answer == false, accessibilityHint: "Not taught: \(label)") {
                    answerSurvey(index, false)
                }
                .frame(width: compact ? 80 : 104)
            }
        }
    }

    private func answerSurvey(_ index: Int, _ value: Bool) {
        Feedback.tap()
        classSurvey[index] = value
        coordinator.userActivity()
    }

    // MARK: - Footer

    /// Pinned below the scrolling content so Confirm is always on screen.
    private func footer(mode: LayoutMode) -> some View {
        let compact = mode == .compact
        let p = theme.palette
        return VStack(spacing: 12) {
            if visibleShiftTasks != nil {
                Text("Tick what you have done. Save to keep working, or clock out.")
                    .font(theme.type.body(compact ? 13 : 15))
                    .foregroundStyle(p.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let blocker = confirmBlocker, employee != nil {
                Label(blocker, systemImage: "info.circle")
                    .font(theme.type.body(compact ? 14 : 16, weight: .semibold))
                    .foregroundStyle(p.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }

            let confirm = Button(action: confirm) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: compact ? 22 : 26, weight: .bold))
                        .accessibilityHidden(true)
                    Text("Confirm \(action)")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!canConfirm || isSaving)
            .accessibilityHint(confirmBlocker ?? "")

            let cancel = Button(role: .cancel) {
                coordinator.goHome()
            } label: {
                Text("That's not me")
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    // With the style's padding, at least 52 pt tall.
                    .frame(minHeight: 26)
            }
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityHint("Cancels without recording a punch")

            // Coordinator mid-shift: save the ticks and stay clocked in.
            // Makes no punch, so nothing above gates it.
            let save = Button(action: saveAndKeepWorking) {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: compact ? 16 : 18, weight: .bold))
                        .accessibilityHidden(true)
                    Text("Save and keep working")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(minHeight: 26)
            }
            .buttonStyle(SecondaryButtonStyle())
            .disabled(isSaving)
            .accessibilityHint("Saves the tasks you ticked. You stay clocked in.")

            let showsSave = visibleShiftTasks != nil
            if mode == .landscape {
                VStack(spacing: 12) {
                    if showsSave { save }
                    HStack(spacing: 14) {
                        cancel.frame(maxWidth: 220)
                        confirm
                    }
                }
            } else {
                VStack(spacing: showsSave ? 10 : 12) {
                    confirm
                    if showsSave { save }
                    cancel
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: confirmBlocker)
        .frame(maxWidth: 560)
        .padding(.horizontal, compact ? 20 : 40)
        .padding(.top, 16)
        .padding(.bottom, compact ? 12 : 28)
        .frame(maxWidth: .infinity)
        .background(
            Rectangle()
                .fill(p.background)
                .overlay(alignment: .top) {
                    Rectangle().fill(p.surfaceStroke).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - Copy

    private func firstName(_ employee: Employee) -> String {
        let first = employee.firstName.trimmingCharacters(in: .whitespaces)
        return first.isEmpty ? employee.displayName : first
    }

    private func greeting(for employee: Employee) -> String {
        // A coordinator with the tasks card may only be checking their list
        // mid-shift, so the screen does not assume they are leaving.
        isClockIn || showsShiftTasks ? "Hi \(firstName(employee))" : "See you soon, \(firstName(employee))"
    }

    private func statusLine(for employee: Employee) -> String {
        if missedPunchFrom != nil { return "You missed a clock-out. Details below." }
        if !isClockIn, let openLog {
            return "Clocked in since \(KioskFormatters.shortTime.string(from: openLog.clockInTime)) as \(openLog.shiftRole.displayName.lowercased())"
        }
        if !isClockIn { return "Currently clocked in" }
        switch employee.profileRole {
        case .instructor: return "Ready to clock in as instructor"
        case .coordinator: return "Ready to clock in as coordinator"
        case .both: return "Ready to clock in"
        }
    }

    private var openTasksMessage: String {
        let open = visibleShiftTasks?.openCount(ticked: shiftTasks.ticked, unticked: shiftTasks.unticked) ?? 0
        let tasks = open == 1 ? "1 assigned task is" : "\(open) assigned tasks are"
        return "\(tasks) still open and there's no note. You can still clock out, but tasks that are often left undone without a note are noted for the studio chair."
    }

    private func missedPunchAlert(date: Date, compact: Bool) -> some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .accessibilityHidden(true)
                Text("Missed clock-out")
                    .font(theme.type.title(compact ? 15 : 17))
            }
            Text("You didn't clock out of your last shift (started \(KioskFormatters.mediumDateTime.string(from: date))). That shift will be closed now and a new clock-in will begin. Please let an admin know.")
                .font(theme.type.body(compact ? 13 : 15))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(p.onWarning)
        .padding(compact ? 14 : 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(p.warningFill)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Data

    private func loadEmployee() {
        let loaded = EmployeeLookup.byID(employeeID, in: modelContext)
        employee = loaded
        guard let loaded else { return }

        // Which announcements has this person already ticked off on some
        // earlier punch? Loaded once per screen: acknowledgement can only
        // change via this screen's own Confirm.
        let ackEmployeeID = loaded.id
        let ackDescriptor = FetchDescriptor<MessageReceipt>(
            predicate: #Predicate {
                $0.employeeID == ackEmployeeID && $0.acknowledgedAt != nil
            }
        )
        acknowledgedMessageIDs = Set(
            ((try? modelContext.fetch(ackDescriptor)) ?? []).map(\.messageID)
        )

        // Pre-fill the inputs based on what side of the punch we're on.
        if isClockIn {
            // Profiles with only one possible role get the answer pre-filled
            // so the picker is auto-skipped; "both" stays nil until the
            // user makes a choice on screen.
            switch loaded.profileRole {
            case .instructor:
                selectedShiftRole = .instructor
                scheduledClasses = 1
            case .coordinator:
                selectedShiftRole = .coordinator
                scheduledClasses = 0
            case .both:
                selectedShiftRole = nil
                scheduledClasses = 1
            }
            openLog = nil
            classSurvey = []
        } else {
            // Clock-out: pull the active shift and pre-size the survey.
            let active = loaded.punchLogs
                .filter { $0.isOpen }
                .sorted { $0.clockInTime > $1.clockInTime }
                .first
            openLog = active
            if let active, active.shiftRole == .instructor, active.scheduledClasses > 0 {
                classSurvey = Array(repeating: nil, count: active.scheduledClasses)
            } else {
                classSurvey = []
            }
            prepareShiftTasks()
        }
    }

    /// Sets the shift choice's default (until the coordinator picks one)
    /// and shows the card once the plan has a task for this employee under
    /// any shift choice, so a mid-day default never hides opening or
    /// closing tasks. Runs on load and again whenever a fresher plan
    /// arrives.
    private func prepareShiftTasks() {
        guard let openLog, let plan = usableShiftPlan(for: openLog) else { return }
        if !shiftTasks.partsChosen {
            let defaults = ShiftTasks.defaultParts(for: openLog, plan: plan, in: modelContext)
            shiftTasks.part = ShiftPart(opened: defaults.opened, closing: defaults.closing)
        }
        if !showsShiftTasks, ShiftTasks.hasTasksForAnyPart(plan, employeeID: openLog.employee?.id) {
            showsShiftTasks = true
        }
    }

    /// The coordinator's sign-off, queued with the punch so it is saved
    /// (or rolled back) with it. Ticks are only the ones made here.
    ///
    /// Mid-shift saves are folded in: the final row carries their keys and
    /// tick times too, minus every tick being taken back, so a shift ends
    /// with exactly one final row. The server ignores `p_undone` once the
    /// run is signed off, so when ticks are being taken back the draft
    /// stays as an undo-only row that sorts (and is sent) first; otherwise
    /// it is deleted in the same save.
    private func recordShiftSignoff(for punch: PunchLog) {
        guard punch.id == openLog?.id else { return }
        let draft = shiftDraft(for: punch.id)
        let board = visibleShiftTasks
        // Without the card (no usable plan for this shift), a draft still
        // goes up with the clock-out so the saved work is not lost.
        guard board != nil || draft != nil else { return }
        let done = board?.tickedHere(shiftTasks.ticked) ?? []
        let now = ShiftTicks(
            keys: done,
            times: ShiftTasks.doneTimes(shiftTasks.tickedAt, done: done),
            undone: board?.untickedHere(shiftTasks.unticked) ?? []
        )
        let folded = ShiftTasks.foldDraft(draft?.ticks, intoFinal: now)
        let signedAt = Date()
        var part = shiftTasks.part
        if board == nil, !shiftTasks.partsChosen {
            let defaults = ShiftTasks.defaultParts(for: punch, plan: syncEngine.shiftPlan, in: modelContext)
            part = ShiftPart(opened: defaults.opened, closing: defaults.closing)
        }
        modelContext.insert(ShiftSignoff(
            punchID: punch.id,
            // One choice, so at most one of these is ever true.
            opened: part.opened,
            closing: part.closing,
            doneKeys: folded.keys,
            note: ShiftTasks.cleanNote(shiftTasks.note),
            // Only boxes ticked on this iPad, and only those being sent.
            signedAt: signedAt,
            doneAt: folded.times,
            doneByName: shortName(for: punch)
        ))
        if folded.undone.isEmpty {
            if let draft { modelContext.delete(draft) }
            return
        }
        let undoAt = signedAt.addingTimeInterval(-0.001)
        if let draft {
            draft.doneKeys = []
            draft.doneAt = [:]
            draft.undoneKeys = folded.undone
            draft.signedAt = undoAt
            draft.needsSync = true
            draft.rejectedReason = nil
        } else {
            modelContext.insert(ShiftSignoff(
                punchID: punch.id,
                opened: false,
                closing: false,
                doneKeys: [],
                note: nil,
                signedAt: undoAt,
                isFinal: false,
                doneByName: shortName(for: punch),
                undoneKeys: folded.undone
            ))
        }
    }

    /// This punch's mid-shift draft, if any (at most one).
    private func shiftDraft(for punchID: UUID) -> ShiftSignoff? {
        var descriptor = FetchDescriptor<ShiftSignoff>(
            predicate: #Predicate { $0.punchID == punchID && $0.isFinal == false },
            sortBy: [SortDescriptor(\.signedAt)]
        )
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }

    private func shortName(for punch: PunchLog) -> String? {
        guard let person = punch.employee ?? employee else { return nil }
        return ShiftTasks.shortName(first: person.firstName, last: person.lastName)
    }

    /// "Save and keep working": stores the boxes ticked on this visit, and
    /// the iPad's own earlier ticks taken back on it, in the punch's one
    /// draft row and goes home. No punch, so no announcement gate, no
    /// note, no "tasks left" question.
    private func saveAndKeepWorking() {
        guard !isSaving, let openLog, let board = visibleShiftTasks else { return }
        coordinator.userActivity()
        let done = board.tickedHere(shiftTasks.ticked)
        let undone = board.untickedHere(shiftTasks.unticked)
        guard !done.isEmpty || !undone.isEmpty else {
            Feedback.tap()
            coordinator.goHome()
            return
        }
        isSaving = true
        let now = Date()
        let saving = ShiftTicks(keys: done, times: ShiftTasks.doneTimes(shiftTasks.tickedAt, done: done), undone: undone)
        let draft = shiftDraft(for: openLog.id)
        let merged = ShiftTasks.updatedDraft(draft?.ticks, saving: saving)
        if let draft {
            draft.doneKeys = merged.keys
            draft.doneAt = merged.times
            draft.undoneKeys = merged.undone
            draft.signedAt = now
            draft.needsSync = true
            draft.rejectedReason = nil
        } else {
            // The shift choice is not stored on a mid-shift save.
            modelContext.insert(ShiftSignoff(
                punchID: openLog.id,
                opened: false,
                closing: false,
                doneKeys: merged.keys,
                note: nil,
                signedAt: now,
                doneAt: merged.times,
                isFinal: false,
                doneByName: shortName(for: openLog),
                undoneKeys: merged.undone
            ))
        }
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            isSaving = false
            Feedback.error()
            coordinator.showToast(
                "Your ticks weren't saved. Please try again.",
                style: .error,
                duration: 6
            )
            return
        }
        Feedback.tap()
        coordinator.showToast("Saved. You are still clocked in.", style: .success)
        coordinator.goHome()
    }

    /// Records that this employee actually saw each announcement rendered
    /// on the screen they just confirmed, linked to the punch it happened
    /// on. Written locally and pushed later — the receipt must survive a
    /// studio with no Wi-Fi just as reliably as the punch does.
    private func recordReceipts(
        for employee: Employee,
        shown: [KioskMessage],
        punchID: UUID?,
        acknowledging: Set<UUID>
    ) {
        let employeeID = employee.id
        let now = Date()
        for message in shown {
            let messageID = message.id
            // A shift shows the same announcement twice — once on the way
            // in, once on the way out — and both confirmations point at the
            // same punch. One receipt per (message, employee, punch) keeps
            // that from looking like the notice was read twice.
            if let punchID {
                var descriptor = FetchDescriptor<MessageReceipt>(
                    predicate: #Predicate {
                        $0.messageID == messageID &&
                        $0.employeeID == employeeID &&
                        $0.punchID == punchID
                    }
                )
                descriptor.fetchLimit = 1
                if let existing = (try? modelContext.fetch(descriptor))?.first {
                    // Same-punch re-display (clock-out after clock-in). If
                    // the box was ticked now but the earlier receipt never
                    // carried the acknowledgement, upgrade it in place.
                    if acknowledging.contains(messageID), existing.acknowledgedAt == nil {
                        existing.acknowledgedAt = now
                        existing.needsSync = true
                    }
                    continue
                }
            }
            let receipt = MessageReceipt(
                messageID: messageID,
                employeeID: employeeID,
                punchID: punchID
            )
            if acknowledging.contains(messageID) {
                receipt.acknowledgedAt = now
            }
            modelContext.insert(receipt)
        }
    }

    /// Saves the punch and only then shows success. If the store refuses
    /// the write, everything this confirm changed is rolled back, the
    /// person stays on this screen with their answers intact, and they are
    /// told plainly that the punch was not recorded.
    private func commit(didClockIn: Bool, then success: AppMode) {
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            isSaving = false
            Feedback.error()
            coordinator.showToast(
                "Your punch wasn't saved. Please try again, or let a coordinator know.",
                style: .error,
                duration: 6
            )
            return
        }
        if didClockIn { Feedback.clockedIn() } else { Feedback.clockedOut() }
        syncEngine.syncAfterPunch()
        coordinator.go(to: success)
    }

    private func confirm() {
        guard let employee else { return }
        guard canConfirm, !isSaving else { return }
        // Tasks left open with no note: ask once, never block.
        if !leavesTasksOpen, let board = visibleShiftTasks,
           board.openCount(ticked: shiftTasks.ticked, unticked: shiftTasks.unticked) > 0,
           ShiftTasks.cleanNote(shiftTasks.note) == nil {
            isAskingAboutOpenTasks = true
            return
        }
        isSaving = true
        coordinator.userActivity()

        // Snapshot before any state changes — after the punch commits the
        // role selection is gone and the filter would produce a different
        // (wrong) set.
        let shownMessages = applicableMessages
        // The ticked box covers exactly the messages it was gating. Confirm
        // can't be reached un-ticked while any of these exist (canConfirm),
        // so an empty set here means nothing needed acknowledging.
        let acknowledging = hasTickedAcknowledgement
            ? Set(messagesToAcknowledge.map(\.id))
            : Set<UUID>()

        if missedPunchFrom != nil {
            // Force-close any still-open prior shifts to the end of the day
            // they began, then start a new shift using the role/classes the
            // user just supplied for this clock-in.
            let openLogs = employee.punchLogs.filter { $0.isOpen }
            let endOfDay = Calendar.current.date(
                bySettingHour: 23, minute: 59, second: 59,
                of: openLogs.first?.clockInTime ?? Date()
            ) ?? Date()
            for log in openLogs {
                log.clockOutTime = endOfDay
                log.wasForcedOut = true
                log.markDirty()
            }
            let role = selectedShiftRole ?? .instructor
            let newLog = PunchLog(
                employee: employee,
                clockInTime: Date(),
                shiftRole: role,
                scheduledClasses: role == .instructor ? scheduledClasses : 0
            )
            modelContext.insert(newLog)
            newLog.markDirty()
            // `isCurrentlyClockedIn` is local bookkeeping with no server
            // column, so the employee row is *not* dirtied — doing so would
            // push a stale copy of their profile on every punch and stomp
            // whatever the portal edited in the meantime.
            employee.isCurrentlyClockedIn = true
            recordReceipts(for: employee, shown: shownMessages, punchID: newLog.id, acknowledging: acknowledging)
            commit(didClockIn: true, then: .punchSuccess(
                name: employee.fullName,
                didClockIn: true,
                employeeID: employee.id,
                punchID: newLog.id
            ))
            return
        }

        if employee.isCurrentlyClockedIn {
            // Clock-out path. Tally the survey before closing the shift so
            // payroll can read `actualClassesTaught` directly.
            var closedPunchID: UUID?
            if let active = openLog ?? employee.punchLogs
                .filter({ $0.isOpen })
                .sorted(by: { $0.clockInTime > $1.clockInTime })
                .first {
                if active.shiftRole == .instructor && !classSurvey.isEmpty {
                    let yes = classSurvey.compactMap { $0 }.filter { $0 }.count
                    active.actualClassesTaught = yes
                } else if active.shiftRole == .coordinator {
                    // No questions asked of coordinators — payroll uses
                    // wall-clock time. Make sure stale class counts from a
                    // mistaken edit don't survive into the export.
                    active.actualClassesTaught = 0
                }
                active.clockOutTime = Date()
                active.markDirty()
                closedPunchID = active.id
                recordShiftSignoff(for: active)
            }
            // Local flag only — see the clock-in path above.
            employee.isCurrentlyClockedIn = false
            recordReceipts(for: employee, shown: shownMessages, punchID: closedPunchID, acknowledging: acknowledging)
            commit(didClockIn: false, then: .punchSuccess(
                name: employee.fullName,
                didClockIn: false,
                employeeID: employee.id,
                punchID: closedPunchID
            ))
        } else {
            // Plain clock-in path.
            let role = selectedShiftRole ?? .instructor
            let log = PunchLog(
                employee: employee,
                clockInTime: Date(),
                shiftRole: role,
                scheduledClasses: role == .instructor ? scheduledClasses : 0
            )
            modelContext.insert(log)
            log.markDirty()
            // Local flag only — see the missed-punch path above.
            employee.isCurrentlyClockedIn = true
            recordReceipts(for: employee, shown: shownMessages, punchID: log.id, acknowledging: acknowledging)
            commit(didClockIn: true, then: .punchSuccess(
                name: employee.fullName,
                didClockIn: true,
                employeeID: employee.id,
                punchID: log.id
            ))
        }
    }
}

/// Announcement card. Uses the same rounded-surface `.card()` shell as the
/// question cards so it reads as part of the same screen, with a gold accent
/// bar + megaphone to mark it as information rather than something the
/// employee has to answer. Shared between the verification screen (where it
/// is passive) and the success screen (where it gates the reset), so the two
/// can never drift into looking like different kinds of notice.
struct AnnouncementCard: View {
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.kioskTheme) private var theme

    let message: KioskMessage

    private var isCompact: Bool { hSizeClass == .compact }

    var body: some View {
        let p = theme.palette
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(p.primaryFill)
                .frame(width: 5)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: isCompact ? 14 : 16, weight: .bold))
                        .foregroundStyle(p.accentText)
                        .accessibilityHidden(true)
                    Text(message.title.isEmpty ? "Studio announcement" : message.title)
                        .font(theme.type.title(isCompact ? 15 : 18))
                        .foregroundStyle(p.text)
                        .multilineTextAlignment(.leading)
                }

                if !message.body.isEmpty {
                    Text(message.body)
                        .font(theme.type.body(isCompact ? 14 : 16))
                        .foregroundStyle(p.textMuted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)
        }
        // The accent bar is a height-greedy shape; without this the card
        // stretches to fill whatever height its container offers (it left a
        // large blank area under short announcements in portrait). Hugging
        // the text keeps the bar exactly as tall as the copy.
        .fixedSize(horizontal: false, vertical: true)
        .card()
        .frame(maxWidth: 560)
        .accessibilityElement(children: .combine)
    }
}

struct PunchSuccessView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(KioskSettings.self) private var settings
    @Environment(\.modelContext) private var modelContext
    @Environment(\.kioskTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// How long the kiosk waits before resetting itself when there is
    /// nothing to acknowledge — just long enough to read your own name.
    private static let autoDismissDelay: TimeInterval = 2.5

    /// Safety net for the acknowledgement state. The screen is meant to be
    /// dismissed by a human tapping "Got it", but someone who badges in and
    /// walks straight to the studio floor must not leave the kiosk parked on
    /// their name. Generous enough to actually read a notice.
    private static let acknowledgeTimeout: TimeInterval = 60

    let name: String
    let didClockIn: Bool
    /// Identify the punch that just happened so the screen can find the
    /// receipts written for it. Nil from call sites with nothing to
    /// acknowledge (registration), which lands on the plain 2.5s behaviour.
    let employeeID: UUID?
    let punchID: UUID?

    @State private var show = false

    /// First name and shift role for the message, looked up once.
    @State private var firstName: String?
    @State private var shiftRole: ShiftRole?

    /// Announcements shown on this punch that this employee has never
    /// acknowledged, with the matching receipts to stamp on "Got it".
    /// Snapshotted once in `onAppear` — the punch is already committed, so
    /// nothing on screen should change underneath the person reading it.
    @State private var pendingMessages: [KioskMessage] = []
    @State private var pendingReceipts: [MessageReceipt] = []

    /// Held so a second punch arriving while this one is still on screen
    /// can't leave an older timer alive to reset the kiosk out from under it.
    @State private var dismissTask: Task<Void, Never>?

    /// Coordinator clock-in: their tasks and their own QR code. Set once in
    /// `loadIdentity`; while set, the screen holds like the announcement
    /// gate (a button, or `acknowledgeTimeout` without a touch).
    @State private var clockInTasks: ClockInTasks?

    private struct ClockInTasks: Equatable {
        var punchID: UUID
        var employeeID: UUID?
        var opened: Bool
    }

    private var needsAcknowledgement: Bool { !pendingMessages.isEmpty }
    private var holdsScreen: Bool { needsAcknowledgement || clockInTasks != nil }

    // Badge reader for the coordinator clock-in hold, mirroring the welcome
    // screen's (same setting, same focus recovery), so the next person's
    // badge is never lost while this screen is up. Never while
    // announcements are pending: there "Got it" stays the only way out.
    @State private var readerWanted = true
    @State private var readerFocused = false
    @State private var refocusGeneration = 0
    /// One accepted read per visit to this screen.
    @State private var hasHandledScan = false
    @State private var appearedAt = Date()

    /// Reads this soon after the screen appears are dropped: a reader can
    /// send the same badge twice.
    private static let scanGrace: TimeInterval = 1.5

    private var acceptsBadgeTaps: Bool {
        clockInTasks != nil && !needsAcknowledgement && settings.acceptsWelcomeBadgeTaps
    }

    private var isOnScreen: Bool {
        if case .punchSuccess = coordinator.mode { return true }
        return false
    }

    private var readerActive: Binding<Bool> {
        Binding(
            get: { readerWanted && acceptsBadgeTaps && !hasHandledScan && isOnScreen },
            set: { readerWanted = $0 }
        )
    }

    private var displayFirstName: String {
        if let firstName, !firstName.isEmpty { return firstName }
        return name.split(separator: " ").first.map(String.init) ?? name
    }

    private var title: String { didClockIn ? "Clocked in" : "Clocked out" }

    /// Role-aware: coordinators aren't told to have a great class.
    private var message: String {
        let who = displayFirstName
        switch (didClockIn, shiftRole) {
        case (true, .coordinator?): return "Have a great shift, \(who)."
        case (true, _): return "Have a great class, \(who)."
        case (false, .coordinator?): return "Thanks for your shift, \(who)."
        case (false, _): return "Thanks for teaching, \(who)."
        }
    }

    var body: some View {
        ZStack {
            KioskBackground()

            LayoutModeReader { mode, size in
                let compact = mode == .compact
                if let clockInTasks {
                    tasksLayout(clockInTasks, mode: mode, size: size)
                } else {
                    switch mode {
                    case .landscape:
                        HStack(spacing: 56) {
                            badge(size: min(240, size.height * 0.34))
                            ScrollView {
                                VStack(alignment: .leading, spacing: 24) {
                                    titleBlock(alignment: .leading, compact: false)
                                    acknowledgementContent
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 40)
                                .frame(minHeight: size.height, alignment: holdsScreen ? .top : .center)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .onScrollPhaseChange { _, phase in
                                if phase != .idle { tasksActivity() }
                            }
                            // Wider for the task list and QR code side by side.
                            .frame(maxWidth: clockInTasks != nil ? 780 : 560)
                        }
                        .padding(.horizontal, 64)
                        .frame(width: size.width, height: size.height)
                    case .portrait, .compact:
                        ScrollView {
                            VStack(spacing: compact ? 24 : 32) {
                                badge(size: compact ? min(180, size.width * 0.5) : 220)
                                titleBlock(alignment: .center, compact: compact)
                                acknowledgementContent
                            }
                            .padding(.horizontal, compact ? 24 : 48)
                            .padding(.vertical, compact ? 24 : 40)
                            .frame(maxWidth: .infinity, minHeight: size.height)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .onScrollPhaseChange { _, phase in
                            if phase != .idle { tasksActivity() }
                        }
                    }
                }
            }

            // Outside the layout switch so rotating never tears it down.
            if acceptsBadgeTaps {
                HiddenRFIDField(
                    isActive: readerActive,
                    refocusGeneration: refocusGeneration,
                    isFocused: $readerFocused
                ) { scanned in
                    handleScan(scanned)
                }
                .frame(width: 1, height: 1)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onAppear {
            show = true
            appearedAt = Date()
            hasHandledScan = false
            readerWanted = true
            let holdsForTasks = loadIdentity()
            // The load result is threaded through explicitly rather than
            // re-read from `pendingMessages`, so the timer length can never
            // depend on when SwiftUI publishes the state write.
            let gated = loadPendingAcknowledgements()
            startDismissTimer(gated: gated || holdsForTasks)
            forceRefocus()
            UIAccessibility.post(notification: .announcement, argument: "\(title). \(message)")
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
            readerWanted = false
        }
        // Coordinator clock-in: a touch restarts the 60-second hold, and
        // re-grants reader focus if iOS dropped it.
        .simultaneousGesture(TapGesture().onEnded {
            tasksActivity()
            if acceptsBadgeTaps, !readerFocused, !hasHandledScan { forceRefocus() }
        })
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, acceptsBadgeTaps, !hasHandledScan {
                readerWanted = true
                forceRefocus()
            }
        }
        // Best-effort, as at clock-out; the card follows the plan.
        .task(id: clockInTasks?.punchID) {
            guard clockInTasks != nil else { return }
            await syncEngine.refreshShiftPlan(timeout: 2)
        }
    }

    private func badge(size: CGFloat) -> some View {
        let p = theme.palette
        let visible = show || reduceMotion
        return ZStack {
            Circle()
                .fill(p.primaryFill)
                .frame(width: size, height: size)
                .shadow(color: p.primaryShadow, radius: 30, y: 12)
                .scaleEffect(visible ? 1 : 0.5)
                .opacity(visible ? 1 : 0)
            Image(systemName: didClockIn ? "checkmark" : "hand.wave.fill")
                .font(.system(size: size * 0.5, weight: .black))
                .foregroundStyle(p.onAccent)
                .scaleEffect(visible ? 1 : 0.2)
                .opacity(visible ? 1 : 0)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.6), value: show)
        .accessibilityHidden(true)
    }

    private func titleBlock(alignment: HorizontalAlignment, compact: Bool) -> some View {
        let titleSize: CGFloat = compact ? 40 : 60
        return VStack(alignment: alignment, spacing: 8) {
            Text(title)
                .font(theme.type.display(titleSize))
                .tracking(theme.type.displayTracking(titleSize))
                .foregroundStyle(theme.palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(theme.type.body(compact ? 18 : 22))
                .foregroundStyle(theme.palette.textMuted)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The punch itself is already committed: these cards are the only
    /// reason the screen is still up.
    @ViewBuilder
    private var acknowledgementContent: some View {
        if needsAcknowledgement {
            VStack(spacing: 16) {
                ForEach(pendingMessages) { message in
                    AnnouncementCard(message: message)
                }
                acknowledgeButton
            }
        }
    }

    private var acknowledgeButton: some View {
        Button(action: acknowledge) {
            Text("Got it")
                .tracking(1)
        }
        .buttonStyle(PrimaryButtonStyle())
        .frame(maxWidth: 560)
        .accessibilityHint("Confirms you've read the announcement")
    }

    // MARK: - Coordinator clock-in

    /// The coordinator clock-in screen. The one action button never
    /// scrolls away: a right-hand column with the QR code in landscape, a
    /// footer in portrait. Only the announcements and tasks scroll.
    @ViewBuilder
    private func tasksLayout(_ tasks: ClockInTasks, mode: LayoutMode, size: CGSize) -> some View {
        switch mode {
        case .landscape:
            HStack(alignment: .top, spacing: 40) {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .center, spacing: 24) {
                        badge(size: 96)
                        titleBlock(alignment: .leading, compact: false)
                    }
                    ScrollView {
                        tasksScrollContent(tasks, showsQR: false)
                            .padding(.bottom, 24)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onScrollPhaseChange { _, phase in
                        if phase != .idle { tasksActivity() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(spacing: 24) {
                    ShiftTasksClockInQR(punchID: tasks.punchID, size: 220)
                    Spacer(minLength: 0)
                    tasksActionButton
                }
                .frame(width: 280)
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
            .frame(width: size.width, height: size.height)
        case .portrait, .compact:
            let compact = mode == .compact
            ScrollView {
                VStack(spacing: compact ? 20 : 24) {
                    badge(size: compact ? 96 : 120)
                    titleBlock(alignment: .center, compact: compact)
                    tasksScrollContent(tasks, showsQR: true)
                }
                .padding(.horizontal, compact ? 24 : 48)
                .padding(.vertical, compact ? 24 : 32)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollPhaseChange { _, phase in
                if phase != .idle { tasksActivity() }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                pinnedFooter(compact: compact)
            }
        }
    }

    /// Pending announcements first, then the tasks.
    private func tasksScrollContent(_ tasks: ClockInTasks, showsQR: Bool) -> some View {
        VStack(spacing: 16) {
            ForEach(pendingMessages) { message in
                AnnouncementCard(message: message)
            }
            ShiftTasksClockInCard(
                punchID: tasks.punchID,
                employeeID: tasks.employeeID,
                opened: tasks.opened,
                showsQR: showsQR
            )
        }
    }

    /// "Got it" while announcements are pending (still the only early way
    /// out), otherwise "Done".
    @ViewBuilder
    private var tasksActionButton: some View {
        if needsAcknowledgement {
            acknowledgeButton
        } else {
            Button(action: finishTasks) {
                Text("Done")
                    .tracking(1)
            }
            .buttonStyle(PrimaryButtonStyle())
            .frame(maxWidth: 560)
            .accessibilityHint("Back to the welcome screen")
        }
    }

    private func pinnedFooter(compact: Bool) -> some View {
        let p = theme.palette
        return tasksActionButton
            .padding(.horizontal, compact ? 24 : 48)
            .padding(.top, 12)
            .padding(.bottom, compact ? 12 : 24)
            .frame(maxWidth: .infinity)
            .background(
                Rectangle()
                    .fill(p.background)
                    .overlay(alignment: .top) {
                        Rectangle().fill(p.surfaceStroke).frame(height: 1)
                    }
                    .ignoresSafeArea(edges: .bottom)
            )
    }

    // MARK: - Reader

    private func forceRefocus() {
        readerWanted = true
        refocusGeneration &+= 1
    }

    /// The next person's badge during the hold: leave for the welcome
    /// screen and handle it exactly as a scan from there.
    private func handleScan(_ raw: String) {
        guard !hasHandledScan, acceptsBadgeTaps, isOnScreen,
              Date().timeIntervalSince(appearedAt) >= Self.scanGrace,
              !RFIDTag.normalize(raw).isEmpty else { return }
        hasHandledScan = true
        dismissTask?.cancel()
        dismissTask = nil
        coordinator.goHome()
        PunchResolver.handle(rawScan: raw, in: modelContext, coordinator: coordinator)
    }

    /// Returns whether this is a coordinator clock-in whose tasks hold the
    /// screen.
    @discardableResult
    private func loadIdentity() -> Bool {
        if let employeeID, let employee = EmployeeLookup.byID(employeeID, in: modelContext) {
            firstName = employee.firstName.trimmingCharacters(in: .whitespaces)
        }
        if let punchID {
            var descriptor = FetchDescriptor<PunchLog>(predicate: #Predicate { $0.id == punchID })
            descriptor.fetchLimit = 1
            let punch = (try? modelContext.fetch(descriptor))?.first
            shiftRole = punch?.shiftRole
            if didClockIn, let punch, punch.shiftRole == .coordinator {
                clockInTasks = ClockInTasks(
                    punchID: punch.id,
                    employeeID: punch.employee?.id ?? employeeID,
                    opened: ShiftTasks.opensAtClockIn(punch, plan: syncEngine.shiftPlan, in: modelContext)
                )
                return true
            }
        }
        return false
    }

    /// A touch on a coordinator's clock-in screen restarts its hold.
    private func tasksActivity() {
        guard clockInTasks != nil, dismissTask != nil else { return }
        startDismissTimer(gated: true)
    }

    private func finishTasks() {
        dismissTask?.cancel()
        dismissTask = nil
        Feedback.tap()
        coordinator.goHome()
    }

    // MARK: - Acknowledgement

    /// Finds the announcements this punch displayed that the employee has
    /// never acknowledged on *any* punch. Once someone has tapped "Got it"
    /// on a notice it keeps appearing on the verification screen but stops
    /// gating the kiosk — nobody should have to dismiss the same sign twice.
    /// Returns whether anything ended up needing acknowledgement.
    @discardableResult
    private func loadPendingAcknowledgements() -> Bool {
        guard let employeeID, let punchID else { return false }

        var mine = FetchDescriptor<MessageReceipt>(
            predicate: #Predicate<MessageReceipt> {
                $0.employeeID == employeeID && $0.punchID == punchID
            }
        )
        mine.fetchLimit = 50
        let thisPunch = (try? modelContext.fetch(mine)) ?? []
        guard !thisPunch.isEmpty else { return false }

        let acknowledged = (try? modelContext.fetch(
            FetchDescriptor<MessageReceipt>(
                predicate: #Predicate<MessageReceipt> {
                    $0.employeeID == employeeID && $0.acknowledgedAt != nil
                }
            )
        )) ?? []
        let acknowledgedIDs = Set(acknowledged.map(\.messageID))

        let unacknowledged = thisPunch.filter { !acknowledgedIDs.contains($0.messageID) }
        guard !unacknowledged.isEmpty else { return false }

        // Receipts survive the message they point at (the portal can delete
        // an announcement at any time), so the card list is driven by the
        // messages that still exist and the receipts follow from those.
        let wanted = Set(unacknowledged.map(\.messageID))
        let messages = (try? modelContext.fetch(
            FetchDescriptor<KioskMessage>(sortBy: [SortDescriptor(\KioskMessage.sortOrder)])
        )) ?? []
        pendingMessages = messages.filter { wanted.contains($0.id) }

        let shownIDs = Set(pendingMessages.map(\.id))
        pendingReceipts = unacknowledged.filter { shownIDs.contains($0.messageID) }
        return !pendingMessages.isEmpty
    }

    /// One timer, replaced rather than stacked, so a rapid second punch can
    /// never inherit the previous screen's countdown.
    private func startDismissTimer(gated: Bool) {
        dismissTask?.cancel()
        let delay = gated ? Self.acknowledgeTimeout : Self.autoDismissDelay
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            coordinator.goHome()
        }
    }

    private func acknowledge() {
        dismissTask?.cancel()
        dismissTask = nil
        Feedback.tap()

        let now = Date()
        for receipt in pendingReceipts {
            receipt.acknowledgedAt = now
            // Re-dirtied even when the seen-only version already reached the
            // server: the push is a whole-row upsert, so the next run simply
            // overwrites that row with the acknowledged one.
            receipt.needsSync = true
        }
        try? modelContext.save()
        syncEngine.syncAfterPunch()
        coordinator.goHome()
    }
}
