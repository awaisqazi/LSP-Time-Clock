import SwiftUI
import SwiftData

/// Full-screen admin mode for handing out RFID badges: pick a person on the
/// left, scan a badge, it's theirs. See `BadgeStationSession` for the rules.
///
/// Deliberately has no search field: the reader is a hardware keyboard, so
/// any focused text field would swallow scans (and iPadOS hides the
/// on-screen keyboard while the reader is attached anyway). The A–Z index
/// and filters stand in for search.
struct BadgeStationView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.scenePhase) private var scenePhase

    @Query private var employees: [Employee]

    let focusEmployeeID: UUID?
    let returnTo: BadgeStationReturn

    @State private var session = BadgeStationSession()
    @State private var fieldActive = true
    @State private var readerReady = false
    @State private var refocusGeneration = 0
    @State private var showingAddPerson = false

    /// Only used to tighten the header on iPhone-width screens; pane
    /// arrangement comes from `LayoutMode`.
    private var isCompact: Bool { hSizeClass == .compact }

    private var divider: some View {
        Rectangle().fill(Theme.surfaceStroke).frame(width: 1)
    }

    var body: some View {
        let roster = BadgeRoster(employees)

        ZStack {
            Theme.backgroundGradient.ignoresSafeArea()

            // The arrangement follows the real container shape (both iPad
            // orientations are "regular" width). All session state lives in
            // `session`, outside these branches, so rotating mid-session keeps
            // the selection, held badge, open confirmation and log.
            LayoutModeReader { mode, size in
                VStack(spacing: 0) {
                    header(roster)

                    switch mode {
                    case .compact:
                        compactBody(roster)
                    case .portrait:
                        // Narrow list column, station gets the rest and
                        // scrolls vertically (plenty of height in portrait).
                        HStack(spacing: 0) {
                            listPane(roster)
                                .frame(width: 340)
                            divider
                            ScrollView {
                                stationPane(roster)
                                    .padding(20)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    case .landscape:
                        // Side by side, station gets the larger share and
                        // arranges itself in two columns so the target, scan
                        // zone, pacing control and Undo fit in ~700 pt of
                        // height without scrolling.
                        HStack(spacing: 0) {
                            listPane(roster)
                                .frame(width: min(400, max(330, size.width * 0.32)))
                            divider
                            ScrollView {
                                stationPane(roster)
                                    .padding(.horizontal, 22)
                                    .padding(.vertical, 16)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }

            HiddenRFIDField(
                isActive: $fieldActive,
                refocusGeneration: refocusGeneration,
                isFocused: $readerReady
            ) { scanned in
                session.handleScan(scanned, context: modelContext)
            }
            .frame(width: 1, height: 1)
            .opacity(0)
            .allowsHitTesting(false)
        }
        // Any tap anywhere re-acquires the reader if it lost focus. Runs
        // alongside (not instead of) the tapped control's own action.
        .simultaneousGesture(TapGesture().onEnded {
            if !readerReady && !showingAddPerson { forceRefocus() }
        })
        .onAppear {
            session.start(focus: focusEmployeeID, context: modelContext)
            fieldActive = true
            forceRefocus()
        }
        .onDisappear { fieldActive = false }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !showingAddPerson {
                fieldActive = true
                forceRefocus()
            }
        }
        .sheet(isPresented: $showingAddPerson, onDismiss: {
            fieldActive = true
            forceRefocus()
        }) {
            BadgeStationAddPersonSheet { newID in
                session.filter = .needsBadge
                session.select(newID, context: modelContext)
            }
        }
    }

    private func forceRefocus() {
        fieldActive = true
        refocusGeneration &+= 1
    }

    private func leave() {
        fieldActive = false
        let destination: AppMode
        switch returnTo {
        case .admin:
            destination = .admin
        case .employeeDetail(let id):
            destination = EmployeeLookup.byID(id, in: modelContext) != nil
                ? .adminEmployeeDetail(employeeID: id)
                : .admin
        }
        coordinator.go(to: destination)
        // Leaving after a burst of badge edits is a good moment to push.
        coordinator.requestSync()
    }

    // MARK: - Header

    private func header(_ roster: BadgeRoster) -> some View {
        HStack(spacing: isCompact ? 10 : 16) {
            Button(action: leave) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                    Text("Done")
                }
                .font(.system(size: isCompact ? 15 : 17, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .padding(.trailing, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Done, leave Badge Station")

            VStack(alignment: .leading, spacing: 5) {
                Text("Badge Station")
                    .font(.system(size: isCompact ? 17 : 22, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text("\(roster.activeBadged) of \(roster.activeCount) active staff have badges")
                    .font(.system(size: isCompact ? 11 : 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                ProgressView(value: Double(roster.activeBadged), total: Double(max(roster.activeCount, 1)))
                    .tint(Theme.success)
                    .frame(maxWidth: 260)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            readerPill

            Button {
                fieldActive = false
                showingAddPerson = true
            } label: {
                Label(isCompact ? "Add" : "Add person", systemImage: "person.crop.circle.badge.plus")
                    .font(.system(size: isCompact ? 13 : 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(Theme.gold))
                    .contentShape(Capsule())
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add person")
        }
        .padding(.horizontal, isCompact ? 14 : 24)
        .padding(.vertical, isCompact ? 10 : 12)
        .background(
            Theme.surface
                .shadow(color: Theme.tan.opacity(0.15), radius: 8, y: 2)
                .ignoresSafeArea(edges: .top)
        )
    }

    private var readerPill: some View {
        Button {
            forceRefocus()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(readerReady ? Theme.success : Theme.danger)
                    .frame(width: 9, height: 9)
                Text(readerReady ? "Reader ready" : (isCompact ? "Reconnect" : "Tap to reconnect reader"))
                    .font(.system(size: isCompact ? 12 : 13, weight: .heavy, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(readerReady ? Theme.success : Theme.danger)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(
                Capsule().fill((readerReady ? Theme.success : Theme.danger).opacity(0.12))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(readerReady ? "Reader ready" : "Reader not connected. Tap to reconnect.")
    }

    // MARK: - Panes

    private func stationPane(_ roster: BadgeRoster) -> some View {
        BadgeStationStationPane(
            session: session,
            roster: roster,
            readerReady: readerReady,
            onReconnect: forceRefocus
        )
    }

    private func listPane(_ roster: BadgeRoster) -> some View {
        let visible = roster.filtered(session.filter)
        let sections = BadgeRoster.sections(visible)
        let showIndex = visible.count > 15 && sections.count > 1

        return VStack(spacing: 0) {
            filterBar(roster)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    if visible.isEmpty {
                        emptyList
                    } else {
                        rows(sections)
                            .padding(.leading, 12)
                            .padding(.trailing, showIndex ? 30 : 12)
                            .padding(.bottom, 24)
                    }
                }
                .overlay(alignment: .trailing) {
                    if showIndex {
                        letterIndex(sections.map(\.letter), proxy: proxy)
                    }
                }
                .onChange(of: session.scrollRequest) { _, _ in
                    guard let id = session.selectedID, visible.contains(where: { $0.id == id }) else { return }
                    proxy.scrollTo(id, anchor: .center)
                }
                .onAppear {
                    if let id = session.selectedID, visible.contains(where: { $0.id == id }) {
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
    }

    private func compactBody(_ roster: BadgeRoster) -> some View {
        let visible = roster.filtered(session.filter)
        let sections = BadgeRoster.sections(visible)
        return ScrollView {
            VStack(spacing: 16) {
                stationPane(roster)
                filterBar(roster)
                if visible.isEmpty {
                    emptyList
                } else {
                    rows(sections)
                }
            }
            .padding(16)
        }
    }

    private func filterBar(_ roster: BadgeRoster) -> some View {
        ViewThatFits(in: .horizontal) {
            filterChips(roster, short: false)
            filterChips(roster, short: true)
        }
    }

    private func filterChips(_ roster: BadgeRoster, short: Bool) -> some View {
        HStack(spacing: 6) {
            chip(short ? "Needs (\(roster.needsCount))" : "Needs badge (\(roster.needsCount))", .needsBadge)
            chip(short ? "Has (\(roster.hasCount))" : "Has badge (\(roster.hasCount))", .hasBadge)
            chip("All", .all)
        }
    }

    private func chip(_ title: String, _ value: BadgeStationSession.ListFilter) -> some View {
        let selected = session.filter == value
        return Button {
            session.filter = value
            Feedback.tap()
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(
                    Capsule()
                        .fill(selected ? Theme.gold : Theme.surface)
                        .overlay(Capsule().stroke(selected ? Theme.gold : Theme.surfaceStroke, lineWidth: 1))
                )
        }
        .buttonStyle(.plain)
    }

    private var emptyList: some View {
        VStack(spacing: 10) {
            Image(systemName: session.filter == .needsBadge ? "checkmark.seal.fill" : "person.crop.circle.badge.questionmark")
                .font(.system(size: 38, weight: .bold))
                .foregroundStyle(session.filter == .needsBadge ? Theme.success : Theme.textFaint)
            Text(session.filter == .needsBadge ? "Everyone active has a badge." : "Nobody here.")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func rows(_ sections: [BadgeRoster.LetterSection]) -> some View {
        LazyVStack(alignment: .leading, spacing: 6, pinnedViews: [.sectionHeaders]) {
            ForEach(sections) { section in
                Section {
                    ForEach(section.people) { emp in
                        row(emp).id(emp.id)
                    }
                } header: {
                    Text(section.letter)
                        .font(.system(size: 12, weight: .heavy, design: .rounded))
                        .tracking(1.5)
                        .foregroundStyle(Theme.textFaint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.cream)
                        .id("section-\(section.letter)")
                }
            }
        }
    }

    private func row(_ emp: Employee) -> some View {
        let selected = session.selectedID == emp.id
        let badgedNow = session.badgedThisSession.contains(emp.id) && emp.hasAssignedCard
        return Button {
            session.select(emp.id, context: modelContext)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                BadgeStationAvatar(employee: emp, size: 44)
                    .opacity(emp.isActive ? 1 : 0.5)

                VStack(alignment: .leading, spacing: 3) {
                    Text(emp.displayName)
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .foregroundStyle(emp.isActive ? Theme.text : Theme.textFaint)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        Text(emp.profileRole.displayName)
                            .font(.system(size: 11, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                        Text("·").foregroundStyle(Theme.textFaint)
                        if emp.hasAssignedCard {
                            Text(emp.rfidTag)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Theme.textMuted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        } else {
                            Text("No badge")
                                .font(.system(size: 12, weight: .heavy, design: .rounded))
                                .foregroundStyle(Theme.goldInk)
                        }
                    }

                    if !emp.isActive || badgedNow {
                        HStack(spacing: 6) {
                            if !emp.isActive { tagCapsule("INACTIVE", tint: Theme.textFaint) }
                            if badgedNow { tagCapsule("BADGED NOW", tint: Theme.success, icon: "checkmark.seal.fill") }
                        }
                    }
                }

                Spacer(minLength: 0)

                if selected {
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.goldInk)
                        .accessibilityLabel("Selected")
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(selected ? Theme.gold.opacity(0.22) : Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(selected ? Theme.gold : Theme.surfaceStroke, lineWidth: selected ? 2 : 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func tagCapsule(_ text: String, tint: Color, icon: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let icon { Image(systemName: icon).font(.system(size: 9, weight: .bold)) }
            Text(text)
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .tracking(1.2)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(tint.opacity(0.16)))
        .foregroundStyle(tint)
    }

    private func letterIndex(_ letters: [String], proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 1) {
            ForEach(letters, id: \.self) { letter in
                Button {
                    proxy.scrollTo("section-\(letter)", anchor: .top)
                    Feedback.tap()
                } label: {
                    Text(letter)
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .frame(width: 24, height: 17)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
        .background(Capsule().fill(Theme.surface.opacity(0.9)))
        .padding(.trailing, 3)
    }
}

// MARK: - BadgeRoster snapshot

/// One pass over the query results per render: sorted order, counts and
/// filtered lists, so the panes don't each re-filter the roster.
struct BadgeRoster {
    let sorted: [Employee]
    let activeCount: Int
    let activeBadged: Int
    var needsCount: Int { activeCount - activeBadged }
    var hasCount: Int { activeBadged }

    init(_ employees: [Employee]) {
        sorted = employees.sorted { BadgeStationSort.precedes($0, $1) }
        var active = 0
        var badged = 0
        for e in employees where e.isActive {
            active += 1
            if e.hasAssignedCard { badged += 1 }
        }
        activeCount = active
        activeBadged = badged
    }

    func filtered(_ filter: BadgeStationSession.ListFilter) -> [Employee] {
        switch filter {
        case .needsBadge: sorted.filter { $0.isActive && $0.isPendingOnboarding }
        case .hasBadge:   sorted.filter { $0.isActive && $0.hasAssignedCard }
        case .all:        sorted
        }
    }

    func employee(_ id: UUID?) -> Employee? {
        guard let id else { return nil }
        return sorted.first { $0.id == id }
    }

    struct LetterSection: Identifiable {
        let letter: String
        var people: [Employee]
        var id: String { letter }
    }

    static func sections(_ people: [Employee]) -> [LetterSection] {
        var result: [LetterSection] = []
        for e in people {
            let letter = BadgeStationSort.sectionLetter(for: e)
            if result.last?.letter == letter {
                result[result.count - 1].people.append(e)
            } else if let idx = result.firstIndex(where: { $0.letter == letter }) {
                result[idx].people.append(e)
            } else {
                result.append(LetterSection(letter: letter, people: [e]))
            }
        }
        return result
    }
}
