import SwiftUI

/// One sheet for Add, Edit and Options, with every field of the website's
/// editor. Nothing saves while the lead is in the form: "Review change"
/// opens the confirmation as the sheet's second page, and its badge step
/// is the last.
struct ShiftTaskEditorSheet: View {
    let model: ShiftTaskAdminModel

    private var showsConfirmation: Bool { model.confirmation?.origin == .editor }

    var body: some View {
        NavigationStack {
            Group {
                if showsConfirmation {
                    ShiftTaskConfirmationContent(model: model, fills: true)
                        .transition(.move(edge: .trailing))
                } else {
                    ShiftTaskEditorForm(model: model)
                        .transition(.move(edge: .leading))
                }
            }
            .animation(.snappy(duration: 0.25), value: showsConfirmation)
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(Theme.goldInk)
        .presentationSizing(.page)
        // Cancel is a button; a swipe should not throw away the form or
        // interrupt a save.
        .interactiveDismissDisabled(true)
    }
}

// MARK: - The form

private struct ShiftTaskEditorForm: View {
    let model: ShiftTaskAdminModel

    private enum Field: Hashable { case text, note }
    @FocusState private var focus: Field?
    /// The empty-task problem waits until the field has been used once,
    /// so a fresh Add form does not open with a red line.
    @State private var textTouched = false

    private var form: ShiftAssignmentForm { model.editor?.form ?? ShiftAssignmentForm() }
    private var problems: ShiftFormProblems { model.editorProblems }
    private var textProblem: String? {
        textTouched || !form.text.isEmpty ? problems.text : nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let notice = model.editor?.notice {
                        ShiftTaskBanner(icon: "exclamationmark.triangle.fill", text: notice, tint: Theme.gold)
                    }
                    taskField.id(Field.text)
                    repeatsField
                    if form.repeats != .once {
                        boundsFields
                    }
                    timeField
                    forField
                    whoField
                    noteField.id(Field.note)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: form.text) { textTouched = true }
            .onChange(of: focus) { old, field in
                if old == .text { textTouched = true }
                guard let field else { return }
                withAnimation { proxy.scrollTo(field, anchor: .center) }
            }
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle(model.editor?.kind == .add ? "Add your own task" : "Edit task")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { model.closeEditor() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                if model.editorCanRemove {
                    Button {
                        focus = nil
                        model.removeFromEditor()
                    } label: {
                        Text("Remove").foregroundStyle(Theme.danger)
                    }
                    .buttonStyle(AdminActionButtonStyle())
                }
                Button("Review change") {
                    focus = nil
                    model.reviewEditorChange()
                }
                .buttonStyle(AdminActionButtonStyle(prominent: true))
                .disabled(!model.canReviewEditorChange)
                .opacity(model.canReviewEditorChange ? 1 : 0.45)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(Theme.surface.shadow(color: Theme.tan.opacity(0.2), radius: 8, y: -2).ignoresSafeArea(edges: .bottom))
        }
    }

    // MARK: Fields

    private var taskField: some View {
        fieldBlock("Task", problem: textProblem) {
            if let fixed = model.editorTaskText {
                Text(verbatim: fixed)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceSubtle))
            } else {
                TextField(ShiftAdmin.textPlaceholder, text: binding(\.text), axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focus, equals: .text)
                    .textInputAutocapitalization(.sentences)
                    .modifier(ShiftTaskInputStyle(hasProblem: textProblem != nil))
                    .accessibilityLabel("Task")
                Text("\(ShiftAdmin.charLength(form.text.trimmingCharacters(in: .whitespacesAndNewlines))) of \(ShiftAdmin.textLimit)")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textFaint)
                    .monospacedDigit()
            }
        }
    }

    private var repeatsField: some View {
        fieldBlock("Repeats", problem: problems.weekdays ?? problems.onDate) {
            HStack(spacing: 8) {
                ForEach(model.editorRepeatChoices, id: \.value) { choice in
                    ShiftTaskChoiceButton(title: choice.label, selected: form.repeats == choice.value) {
                        model.setRepeat(choice.value)
                    }
                }
            }
            if form.repeats == .weekly {
                HStack(spacing: 6) {
                    ForEach(ShiftAdmin.weekdayChoices, id: \.value) { day in
                        let on = form.weekdays.contains(day.value)
                        Button {
                            model.toggleWeekday(day.value)
                        } label: {
                            Text(day.short)
                                .font(.system(size: 15, weight: .heavy, design: .rounded))
                                .foregroundStyle(on ? Color.white : Theme.text)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(on ? Theme.text : Theme.surface)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(Theme.surfaceStroke, lineWidth: 1.5)
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(AdminRowButtonStyle())
                        .accessibilityLabel(day.long)
                        .accessibilityAddTraits(on ? [.isSelected] : [])
                    }
                }
            }
            if let hint = model.editorOnceHint {
                Text(hint)
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
            }
        }
    }

    private var boundsFields: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) {
                optionalDate("From (optional)", keyPath: \.startsOn, problem: nil)
                optionalDate("Until (optional)", keyPath: \.endsOn, problem: problems.endsOn)
            }
            VStack(alignment: .leading, spacing: 24) {
                optionalDate("From (optional)", keyPath: \.startsOn, problem: nil)
                optionalDate("Until (optional)", keyPath: \.endsOn, problem: problems.endsOn)
            }
        }
    }

    private func optionalDate(_ label: String, keyPath: WritableKeyPath<ShiftAssignmentForm, String>,
                              problem: String?) -> some View {
        let value = form[keyPath: keyPath]
        return fieldBlock(label, problem: problem) {
            HStack(spacing: 10) {
                if let date = ShiftTaskEditorDates.date(from: value) {
                    DatePicker(label, selection: Binding(
                        get: { date },
                        set: { new in model.updateForm { $0[keyPath: keyPath] = ShiftTaskEditorDates.string(from: new) } }
                    ), displayedComponents: .date)
                    .labelsHidden()
                    .environment(\.timeZone, ShiftTaskEditorDates.calendar.timeZone)
                    .frame(minHeight: 44)
                    ShiftTaskPillButton(title: "Clear") { model.updateForm { $0[keyPath: keyPath] = "" } }
                        .accessibilityLabel("Clear \(label)")
                } else {
                    ShiftTaskPillButton(title: "Pick a day", icon: "calendar") {
                        let start = model.editor?.date ?? model.today
                        model.updateForm { $0[keyPath: keyPath] = start }
                    }
                    .accessibilityLabel("Pick a day for \(label)")
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var timeField: some View {
        fieldBlock("Time (optional)", problem: nil) {
            HStack(spacing: 10) {
                if let time = ShiftTaskEditorDates.time(from: form.atTime) {
                    DatePicker("Time", selection: Binding(
                        get: { time },
                        set: { new in model.updateForm { $0.atTime = ShiftTaskEditorDates.clock(from: new) } }
                    ), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .environment(\.timeZone, ShiftTaskEditorDates.calendar.timeZone)
                    .frame(minHeight: 44)
                    ShiftTaskPillButton(title: "Clear") { model.updateForm { $0.atTime = "" } }
                        .accessibilityLabel("Clear the time")
                } else {
                    ShiftTaskPillButton(title: "Set a time", icon: "clock") {
                        model.updateForm { $0.atTime = "09:00" }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var forField: some View {
        fieldBlock("For", problem: nil) {
            if let fixed = model.editorFixedWhenLine {
                Text(fixed)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) {
                    ForEach(ShiftAdmin.whenOptions, id: \.value) { option in
                        ShiftTaskChoiceButton(title: option.label, selected: form.shift == option.value) {
                            model.updateForm { $0.shift = option.value }
                        }
                    }
                }
            }
        }
    }

    private var whoField: some View {
        let options = model.editorWhoOptions
        let current = options.first { $0.id == form.employeeID }?.name ?? ShiftAdmin.anyCoordinator
        return fieldBlock("Who", problem: nil) {
            Menu {
                Picker("Who", selection: binding(\.employeeID)) {
                    ForEach(options, id: \.id) { option in
                        Text(verbatim: option.name).tag(option.id)
                    }
                }
            } label: {
                HStack {
                    Text(verbatim: current)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.textMuted)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Theme.surfaceStroke, lineWidth: 1.5)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .accessibilityLabel("Who, \(current)")
        }
    }

    private var noteField: some View {
        fieldBlock("Note (optional)", problem: problems.note) {
            TextField(ShiftAdmin.notePlaceholder, text: binding(\.note), axis: .vertical)
                .lineLimit(1...3)
                .focused($focus, equals: .note)
                .textInputAutocapitalization(.sentences)
                .modifier(ShiftTaskInputStyle(hasProblem: problems.note != nil))
                .accessibilityLabel("Note")
            Text("\(ShiftAdmin.charLength(form.note.trimmingCharacters(in: .whitespacesAndNewlines))) of \(ShiftAdmin.noteLimit)")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textFaint)
                .monospacedDigit()
        }
    }

    // MARK: Helpers

    private func binding(_ keyPath: WritableKeyPath<ShiftAssignmentForm, String>) -> Binding<String> {
        Binding(
            get: { model.editor?.form[keyPath: keyPath] ?? "" },
            set: { new in model.updateForm { $0[keyPath: keyPath] = new } }
        )
    }

    private func fieldBlock<Content: View>(_ label: String, problem: String?,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.system(size: 14, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.textMuted)
                .accessibilityAddTraits(.isHeader)
            content()
            if let problem {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .accessibilityHidden(true)
                    Text(problem)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.danger)
            }
        }
    }
}

/// A large single-choice button ("Just this day", "Every shift").
private struct ShiftTaskChoiceButton: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selected ? Theme.gold.opacity(0.22) : Theme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(selected ? Theme.goldInk : Theme.surfaceStroke, lineWidth: selected ? 2.5 : 1.5)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AdminRowButtonStyle())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct ShiftTaskInputStyle: ViewModifier {
    let hasProblem: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 17, weight: .medium, design: .rounded))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(hasProblem ? Theme.danger : Theme.surfaceStroke, lineWidth: 1.5)
                    )
            )
    }
}

/// "YYYY-MM-DD" and "HH:MM" to and from the date pickers, in the studio's
/// time zone (the same calendar the rest of the shift tasks use).
private enum ShiftTaskEditorDates {
    static var calendar: Calendar { ShiftTasks.chicagoCalendar }

    static func date(from string: String) -> Date? {
        guard let clean = ShiftAdmin.cleanDate(string) else { return nil }
        let parts = clean.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    static func string(from date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func time(from string: String) -> Date? {
        let parts = string.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) else { return nil }
        let today = calendar.dateComponents([.year, .month, .day], from: Date())
        return calendar.date(from: DateComponents(year: today.year, month: today.month, day: today.day,
                                                  hour: parts[0], minute: parts[1]))
    }

    static func clock(from date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}
