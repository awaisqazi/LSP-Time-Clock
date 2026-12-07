import SwiftUI

/// Coordinator clock-out card: today's assigned tasks to tick off, the one
/// shift choice (opening, closing or mid-day) that decides which of them
/// apply, and a note for whatever
/// didn't get done. Never gates the punch; `VerificationView` owns the
/// answers (`ShiftTasksForm`) and records the sign-off on Confirm.
struct ShiftTasksCard: View {
    @Environment(\.kioskTheme) private var theme
    @Environment(\.horizontalSizeClass) private var hSizeClass

    // Kiosk type is set in points; these follow Dynamic Type from there.
    @ScaledMetric(relativeTo: .title3) private var titleSize: CGFloat = 19
    @ScaledMetric(relativeTo: .body) private var rowSize: CGFloat = 18
    @ScaledMetric(relativeTo: .footnote) private var detailSize: CGFloat = 15
    @ScaledMetric(relativeTo: .body) private var checkSize: CGFloat = 30

    let board: ShiftTasksBoard
    @Binding var form: ShiftTasksForm
    /// The punch being closed: the corner QR code opens this coordinator's
    /// own phone checklist. Nil hides it.
    var punchID: UUID? = nil
    var onActivity: () -> Void = {}

    @FocusState private var noteFocused: Bool

    private var isCompact: Bool { hSizeClass == .compact }
    private var doneCount: Int { board.doneCount(ticked: form.ticked, unticked: form.unticked) }
    private var openCount: Int { board.openCount(ticked: form.ticked, unticked: form.unticked) }
    private var countLine: String { "\(doneCount) of \(board.rows.count) done" }

    /// Signed off on a phone with nothing left: a summary, nothing to do.
    private var isSummaryOnly: Bool { board.signedOffElsewhere && openCount == 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            if isSummaryOnly {
                Text("Shift tasks signed off on your phone.")
                    .font(theme.type.body(detailSize + 1, weight: .semibold))
                    .foregroundStyle(theme.palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                partChooser
                if board.rows.isEmpty {
                    Text("Nothing assigned for this shift.")
                        .font(theme.type.body(detailSize))
                        .foregroundStyle(theme.palette.textMuted)
                } else {
                    VStack(spacing: 10) {
                        ForEach(board.rows) { row in
                            taskRow(row)
                        }
                    }
                }
                if openCount > 0 {
                    noteField
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .animation(.easeInOut(duration: 0.2), value: openCount > 0)
        .onChange(of: form.note) { _, note in
            if note.count > ShiftTasks.noteLimit {
                form.note = String(note.prefix(ShiftTasks.noteLimit))
            }
            onActivity()
        }
    }

    // MARK: - Pieces

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            titleBlock
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsQR, let punchID {
                QRCodeView(
                    url: ShiftTasks.checklistURL(punchID: punchID),
                    size: 108,
                    label: "QR code: finish your shift checklist on your phone"
                )
            }
        }
    }

    private var showsQR: Bool { !isCompact && punchID != nil }

    private var titleBlock: some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: "checklist")
                    .font(.system(size: titleSize - 1, weight: .bold))
                    .foregroundStyle(p.accentText)
                    .accessibilityHidden(true)
                Text("Shift tasks")
                    .font(theme.type.title(titleSize))
                    .foregroundStyle(p.text)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(countLine)
                .font(theme.type.body(detailSize, weight: .semibold))
                .foregroundStyle(p.textMuted)
                .contentTransition(.numericText())
            // Beside the QR code rather than under it, so the header is
            // only as tall as the code.
            if showsQR {
                Text("Or finish on your phone")
                    .font(theme.type.body(detailSize, weight: .semibold))
                    .foregroundStyle(p.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
    }

    /// One choice: nobody opens and closes in one shift.
    private var partChooser: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Which shift is this?")
                .font(theme.type.body(rowSize, weight: .semibold))
                .foregroundStyle(theme.palette.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                ForEach([ShiftPart.opening, .closing, .midDay], id: \.self) { part in
                    ChoiceChip(
                        label: part.label,
                        isSelected: form.part == part,
                        minHeight: 52,
                        accessibilityHint: "Which shift is this?"
                    ) {
                        Feedback.tap()
                        form.part = part
                        form.partsChosen = true
                        onActivity()
                    }
                }
            }
        }
    }

    private func taskRow(_ row: ShiftTasksBoard.Row) -> some View {
        let p = theme.palette
        // Done by someone else, on a phone, or on a signed-off run: read
        // only. The iPad's own earlier tick (`mine`) can be taken back.
        let locked = row.done != nil && !row.mine
        let takenBack = row.mine && form.unticked.contains(row.task.key)
        let isOn = (row.done != nil && !takenBack) || form.ticked.contains(row.task.key)
        let detail = ShiftTasks.detailLine(row.task)
        let doneLine: String? = if let done = row.done, !takenBack { Self.doneLabel(done) } else { nil }

        return Button {
            guard !locked else { return }
            Feedback.tap()
            if row.mine {
                form.toggleMine(row.task.key)
            } else {
                form.toggle(row.task.key)
            }
            onActivity()
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: checkSize, weight: .semibold))
                    .foregroundStyle(isOn ? p.checkOn : p.checkOff)
                    .opacity(locked ? 0.6 : 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.task.text)
                        .font(theme.type.body(rowSize, weight: .semibold))
                        .foregroundStyle(p.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail {
                        Text(detail)
                            .font(theme.type.body(detailSize))
                            .foregroundStyle(p.textMuted)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let doneLine {
                        Text(doneLine)
                            .font(theme.type.body(detailSize, weight: .semibold))
                            .foregroundStyle(p.successText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, isCompact ? 12 : 16)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(p.chipFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(p.chipStroke, lineWidth: 1.5)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([row.task.text, detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(doneLine ?? (isOn ? "Done" : "Not done"))
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : [.isToggle])
        .accessibilityHint(locked ? "Already done today" : (row.mine && isOn ? "Tap to untick" : ""))
    }

    private var noteField: some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 10) {
            TextField(
                "What got in the way?",
                text: $form.note,
                prompt: Text("What got in the way?").foregroundStyle(p.textFaint),
                axis: .vertical
            )
            .lineLimit(2...6)
            .font(theme.type.body(rowSize))
            .foregroundStyle(p.text)
            .tint(p.accent)
            .focused($noteFocused)
            .padding(14)
            .frame(minHeight: 56, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(p.chipFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(noteFocused ? p.accent : p.chipStroke, lineWidth: 1.5)
                    )
            )

            Text("You can still clock out. Assigned tasks that are often left undone without a note are noted for the studio chair.")
                .font(theme.type.body(detailSize))
                .foregroundStyle(p.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .transition(.opacity)
    }

    /// "Done, Ana R. 9:12 AM"; whatever of the name and time is known.
    static func doneLabel(_ done: ShiftTaskDone) -> String {
        let who = [done.name, done.at.map { KioskFormatters.shortTime.string(from: $0) }]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return who.isEmpty ? "Done" : "Done, \(who)"
    }
}
