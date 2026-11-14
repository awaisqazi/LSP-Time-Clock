import SwiftUI
import SwiftData

/// Right-hand "station": who the next scan is for, what a scan will do
/// right now, any question awaiting an answer, and the session log.
///
/// Every confirmation is an in-view panel, never `.alert` /
/// `.confirmationDialog`: the reader ends each read with a hardware Return,
/// which would press a system alert's default button.
struct BadgeStationStationPane: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.layoutMode) private var layoutMode

    let session: BadgeStationSession
    let roster: BadgeRoster
    let readerReady: Bool
    let onReconnect: () -> Void

    /// Tighter type and padding: phone width, and landscape where the
    /// station is split into two ~380 pt columns.
    private var isCompact: Bool { layoutMode != .portrait }
    private var target: Employee? { roster.employee(session.selectedID) }
    private var allSet: Bool { roster.activeCount > 0 && roster.needsCount == 0 }

    var body: some View {
        if layoutMode.isLandscape {
            landscapeBody
        } else {
            stackedBody
        }
    }

    /// Portrait and compact: one column, read top to bottom.
    private var stackedBody: some View {
        VStack(alignment: .leading, spacing: isCompact ? 14 : 18) {
            pacingControl

            if let outcome = session.outcome {
                outcomeBanner(outcome)
            }

            if let target {
                personCard(target)
            } else if allSet {
                allSetCard
            }

            interactionZone

            if !session.log.isEmpty {
                sessionLog
            }
        }
    }

    /// Landscape (~800 x 700 pt available): pacing + Undo on one row, then
    /// "who" (outcome + person) beside "what a scan does" (scan zone or the
    /// confirmation panel), so everything that matters sits above the fold.
    /// The session log follows below and may scroll.
    private var landscapeBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                Picker("After each badge", selection: Binding(
                    get: { session.pacing },
                    set: { session.pacing = $0; Feedback.tap() }
                )) {
                    ForEach(BadgeStationSession.Pacing.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 380)
                Spacer(minLength: 0)
                if session.canUndo {
                    undoButton
                }
            }

            if session.outcome == nil && target == nil && !allSet {
                // Nothing to show on the "who" side yet: let the scan zone
                // use the full width instead of leaving a blank column.
                interactionZone
            } else {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        if let outcome = session.outcome {
                            outcomeBanner(outcome)
                        }
                        if let target {
                            personCard(target)
                        } else if allSet {
                            allSetCard
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)

                    interactionZone
                        .frame(maxWidth: .infinity, alignment: .top)
                }
            }

            if !session.log.isEmpty {
                sessionLog
            }
        }
    }

    // MARK: - Pacing

    private var pacingControl: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AFTER EACH BADGE")
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(2)
                .foregroundStyle(Theme.textFaint)
            Picker("After each badge", selection: Binding(
                get: { session.pacing },
                set: { session.pacing = $0; Feedback.tap() }
            )) {
                ForEach(BadgeStationSession.Pacing.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(session.pacing == .downTheList
                 ? "The next person who needs a badge is selected automatically."
                 : "Nobody is selected after a badge — tap the next person yourself.")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
        }
    }

    // MARK: - Outcome

    private func outcomeBanner(_ outcome: BadgeStationSession.Outcome) -> some View {
        let tint = color(for: outcome.style)
        // Landscape already shows Undo in the always-visible top row; a
        // second one in the banner meant two Undo buttons on screen.
        let showUndo = outcome.undoActionID != nil
            && session.log.first?.id == outcome.undoActionID
            && session.canUndo
            && !layoutMode.isLandscape
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon(for: outcome.style))
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(outcome.title)
                    .font(.system(size: isCompact ? 17 : 20, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = outcome.detail {
                    Text(detail)
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let id = outcome.showEmployeeID, let name = outcome.showEmployeeName, session.held == nil {
                    Button {
                        session.select(id, context: modelContext, applyHold: false)
                    } label: {
                        Text("Show \(name)")
                            .font(.system(size: 14, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.surfaceStroke, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
            if showUndo {
                undoButton
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(tint.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(tint.opacity(0.5), lineWidth: 1.5)
                )
        )
    }

    private var undoButton: some View {
        Button {
            session.undoLast(context: modelContext)
        } label: {
            Label("Undo", systemImage: "arrow.uturn.backward")
                .font(.system(size: 14, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(Capsule().fill(Theme.surface))
                .overlay(Capsule().stroke(Theme.surfaceStroke, lineWidth: 1.5))
                .contentShape(Capsule())
                .fixedSize()
        }
        .buttonStyle(.plain)
    }

    // MARK: - Person

    private func personCard(_ emp: Employee) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                BadgeStationAvatar(employee: emp, size: isCompact ? 64 : 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text(emp.displayName)
                        .font(.system(size: isCompact ? 26 : 34, weight: .black, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if !emp.email.isEmpty {
                        Text(emp.email)
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                            // Wrap rather than cut the middle out of a long
                            // address ("ruthie.maldon…@example.com").
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !emp.isActive {
                        Text("INACTIVE — can't clock in")
                            .font(.system(size: 11, weight: .heavy, design: .rounded))
                            .tracking(1.2)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Theme.textFaint.opacity(0.16)))
                            .foregroundStyle(Theme.textFaint)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    session.clearSelection()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Theme.textFaint)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear selection")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("CLASSIFICATION")
                    .font(.system(size: 11, weight: .heavy, design: .rounded))
                    .tracking(2)
                    .foregroundStyle(Theme.textFaint)
                Picker("Classification", selection: Binding(
                    get: { emp.profileRole },
                    set: { setClassification($0, for: emp) }
                )) {
                    ForEach(EmployeeRole.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: 12) {
                Image(systemName: "wave.3.right")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(emp.hasAssignedCard ? Theme.success : Theme.goldInk)
                VStack(alignment: .leading, spacing: 2) {
                    Text("CURRENT BADGE")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .tracking(1.5)
                        .foregroundStyle(Theme.textFaint)
                    if emp.hasAssignedCard {
                        Text(emp.rfidTag)
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    } else {
                        Text("No badge yet")
                            .font(.system(size: 16, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.goldInk)
                    }
                }
                Spacer(minLength: 0)
                if emp.hasAssignedCard {
                    Button {
                        session.requestRemove(for: emp)
                    } label: {
                        Text("Remove badge")
                            .font(.system(size: 14, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(Capsule().stroke(Theme.danger.opacity(0.5), lineWidth: 1.5))
                            .contentShape(Capsule())
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.surfaceSubtle)
            )
        }
        .card()
    }

    private var allSetCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 40, weight: .bold))
                .foregroundStyle(Theme.success)
            VStack(alignment: .leading, spacing: 4) {
                Text("All set — every active person has a badge")
                    .font(.system(size: isCompact ? 18 : 22, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Scan any badge to see whose it is, or pick someone to replace or remove theirs.")
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // MARK: - Interaction zone

    @ViewBuilder
    private var interactionZone: some View {
        if let prompt = session.prompt {
            promptPanel(prompt)
        } else if let pending = session.pendingRepeat {
            repeatPanel(pending)
        } else if let held = session.held {
            holdPanel(held)
        } else {
            scanZone
        }
    }

    private var scanZone: some View {
        let (lead, headline, detail) = scanInstruction
        return Button(action: onReconnect) {
            VStack(spacing: 10) {
                Image(systemName: readerReady ? "wave.3.right.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: isCompact ? 40 : 52, weight: .bold))
                    .foregroundStyle(readerReady ? Theme.gold : Theme.danger)
                if let lead {
                    Text(lead.uppercased())
                        .font(.system(size: 12, weight: .heavy, design: .rounded))
                        .tracking(2)
                        .foregroundStyle(Theme.textFaint)
                }
                Text(headline)
                    .font(.system(size: isCompact ? 22 : 28, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if !readerReady {
                    Text("Reader not connected — tap here to reconnect")
                        .font(.system(size: 14, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.danger)
                        .padding(.top, 4)
                }
            }
            .padding(.vertical, isCompact ? 22 : 30)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(
                                readerReady ? Theme.gold : Theme.danger,
                                style: StrokeStyle(lineWidth: 2.5, dash: [9, 6])
                            )
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// (small lead-in, headline, detail) — what a scan does right now.
    private var scanInstruction: (String?, String, String) {
        if let target {
            if target.hasAssignedCard {
                return ("Scan for \(target.displayName)",
                        "Scan to test or replace this badge",
                        "\(target.firstName)'s own badge will confirm it works. A different, new badge will ask before replacing \(target.rfidTag).")
            }
            return ("Next badge goes to",
                    target.displayName,
                    session.pacing == .downTheList
                        ? "Scan a badge to give it to them. Then the next person who needs a badge is selected."
                        : "Scan a badge to give it to them. Then pick the next person yourself.")
        }
        if allSet {
            return (nil, "Scan any badge to see whose it is", "Nobody is selected, so a scan won't change anything.")
        }
        return (nil, "Tap a person on the left, then scan",
                "Or scan a badge now: you'll see whose it is, or a new badge is held until you tap who it belongs to.")
    }

    private func promptPanel(_ prompt: BadgeStationSession.Prompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch prompt {
            case let .move(tag, _, ownerName, ownerInactive, targetID):
                let targetName = roster.employee(targetID)?.displayName ?? "this person"
                let targetOld = roster.employee(targetID).flatMap { $0.hasAssignedCard ? $0.rfidTag : nil }
                panelTitle("This badge already belongs to \(ownerName)\(ownerInactive ? " (inactive)" : "")",
                           icon: "exclamationmark.triangle.fill", tint: Theme.gold)
                tagRow("Badge", tag)
                Text("Keep it with \(ownerName), or move it to \(targetName)? Moving takes it away from \(ownerName) — they'll need a new badge."
                     + (targetOld.map { " \(targetName)'s current badge \($0) will stop working." } ?? ""))
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                buttons(
                    primary: ("Keep with \(ownerName)", { session.cancelPrompt() }),
                    secondary: ("Move to \(targetName)", { session.confirmPrompt(context: modelContext) }),
                    secondaryTint: Theme.text
                )
            case let .replace(newTag, oldTag, targetID):
                let name = roster.employee(targetID)?.displayName ?? "this person"
                panelTitle("Replace \(name)'s badge?", icon: "arrow.triangle.2.circlepath", tint: Theme.gold)
                tagRow("Current", oldTag)
                tagRow("New", newTag)
                Text("The current badge will stop working once replaced.")
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                buttons(
                    primary: ("Cancel", { session.cancelPrompt() }),
                    secondary: ("Replace badge", { session.confirmPrompt(context: modelContext) }),
                    secondaryTint: Theme.text
                )
            case let .remove(tag, targetID):
                let emp = roster.employee(targetID)
                let name = emp?.displayName ?? "this person"
                panelTitle("Remove \(name)'s badge?", icon: "minus.circle.fill", tint: Theme.danger)
                tagRow("Badge", tag)
                Text("The badge stops working for \(emp?.firstName ?? name) and can be given to someone else. They'll be back in Needs badge.")
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                buttons(
                    primary: ("Cancel", { session.cancelPrompt() }),
                    secondary: ("Remove badge", { session.confirmPrompt(context: modelContext) }),
                    secondaryTint: Theme.danger
                )
            }

            Label(session.ignoredScanWhilePrompting
                  ? "A scan was ignored — choose an option above first."
                  : "Scanning is paused until you choose.",
                  systemImage: session.ignoredScanWhilePrompting ? "hand.raised.fill" : "pause.circle")
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .foregroundStyle(session.ignoredScanWhilePrompting ? Theme.danger : Theme.textFaint)
        }
        .padding(isCompact ? 18 : 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Theme.gold, lineWidth: 2.5)
                )
        )
    }

    private func repeatPanel(_ pending: BadgeStationSession.PendingRepeat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            panelTitle("Unusual read — tap the same badge again", icon: "questionmark.diamond.fill", tint: Theme.gold)
            tagRow("Read", pending.tag)
            Text(pending.reason)
                .font(.system(size: 15, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text(target.map { "If the second read matches, it goes to \($0.displayName)." }
                 ?? "If the second read matches, it'll be held until you pick its owner.")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Button("Cancel") { session.cancelRepeat() }
                .buttonStyle(SecondaryButtonStyle())
                .frame(maxWidth: 220)
        }
        .padding(isCompact ? 18 : 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Theme.gold, lineWidth: 2.5)
                )
        )
    }

    private func holdPanel(_ held: BadgeStationSession.HeldBadge) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            panelTitle("Unassigned badge \(held.tag) — pick who it belongs to",
                       icon: "hand.point.left.fill", tint: Theme.gold)
            Text("Tap their name on the left and it's theirs. Scanning a different badge replaces this one. Released automatically after a minute.")
                .font(.system(size: 15, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            Button("Dismiss") { session.dismissHold() }
                .buttonStyle(SecondaryButtonStyle())
                .frame(maxWidth: 220)
        }
        .padding(isCompact ? 18 : 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Theme.gold.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Theme.gold, lineWidth: 2.5)
                )
        )
    }

    private func panelTitle(_ text: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: isCompact ? 19 : 23, weight: .black, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tagRow(_ label: String, _ tag: String) -> some View {
        HStack(spacing: 10) {
            Text(label.uppercased())
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(1.5)
                .foregroundStyle(Theme.textFaint)
                .frame(width: 70, alignment: .leading)
            Text(tag)
                .font(.system(size: 20, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
    }

    private func buttons(
        primary: (String, () -> Void),
        secondary: (String, () -> Void),
        secondaryTint: Color
    ) -> some View {
        let primaryButton = Button(action: primary.1) {
            Text(primary.0).lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8)
        }
        .buttonStyle(PrimaryButtonStyle())

        let secondaryButton = Button(action: secondary.1) {
            Text(secondary.0)
                .foregroundStyle(secondaryTint)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.8)
        }
        .buttonStyle(SecondaryButtonStyle())

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                primaryButton
                secondaryButton
            }
            .frame(minWidth: 420)
            VStack(spacing: 10) {
                primaryButton
                secondaryButton
            }
        }
    }

    // MARK: - Session log

    private var sessionLog: some View {
        DashboardCard(
            "This session",
            // Landscape already shows Undo in the always-visible top row.
            trailing: session.canUndo && !layoutMode.isLandscape ? AnyView(undoButton) : nil
        ) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(session.log.prefix(12)) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(Self.timeFormatter.string(from: entry.date))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.textFaint)
                            .frame(width: 84, alignment: .leading)
                        Text(entry.summary)
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(entry.undone ? Theme.textFaint : Theme.text)
                            .strikethrough(entry.undone)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if entry.undone {
                            Text("UNDONE")
                                .font(.system(size: 9, weight: .heavy, design: .rounded))
                                .tracking(1.2)
                                .foregroundStyle(Theme.textFaint)
                        }
                    }
                }
                if session.log.count > 12 {
                    Text("+ \(session.log.count - 12) earlier")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textFaint)
                }
            }
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm:ss a"
        return f
    }()

    // MARK: - Mutations owned by the view

    /// Same semantics as the old bulk-onboarding "Step 2": saved at once.
    private func setClassification(_ role: EmployeeRole, for emp: Employee) {
        guard emp.profileRole != role else { return }
        emp.profileRole = role
        emp.markDirty()
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            Feedback.error()
            coordinator.showToast("Couldn't save classification: \(error.localizedDescription)", style: .error)
            return
        }
        Feedback.success()
        coordinator.showToast("\(emp.displayName): \(role.displayName)", style: .success)
    }

    // MARK: - Style helpers

    private func color(for style: BadgeStationSession.Outcome.Style) -> Color {
        switch style {
        case .success: Theme.success
        case .info:    Theme.tan
        case .warning: Theme.gold
        case .error:   Theme.danger
        }
    }

    private func icon(for style: BadgeStationSession.Outcome.Style) -> String {
        switch style {
        case .success: "checkmark.circle.fill"
        case .info:    "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error:   "xmark.octagon.fill"
        }
    }
}
