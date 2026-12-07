import SwiftUI

/// Shift Tasks, By day: "Pick from the manual". Ticks are collected, not
/// saved one by one: a tick, an untick, All or None only marks the task
/// as waiting, and the bar at the bottom of the screen ("3 changes not
/// saved yet", Review changes, Discard) sends them through one
/// confirmation and one badge scan. "Options", "Undo" and "Remove every
/// day" open their own confirmation.
struct ShiftTaskLibraryCard: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        DashboardCard(ShiftAdmin.libraryTitle) {
            VStack(alignment: .leading, spacing: 22) {
                ForEach(model.libraryParts) { part in
                    partView(part)
                }
            }
        }
    }

    private func partView(_ part: ShiftTaskAdminModel.LibraryPart) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(part.label)
                    .font(.system(size: 17, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                if let hint = part.hint {
                    Text(hint)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(part.groups) { group in
                groupView(group)
            }
        }
    }

    private func groupView(_ group: ShiftTaskAdminModel.LibraryGroupRow) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: group.title)
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(group.countLine)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ShiftTaskPillButton(title: "All") { model.setGroup(group.id, on: true) }
                    .disabled(!group.canAll)
                    .accessibilityLabel("All of \(group.title)")
                ShiftTaskPillButton(title: "None") { model.setGroup(group.id, on: false) }
                    .disabled(!group.canNone)
                    .accessibilityLabel("None of \(group.title)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.surfaceSubtle)

            ForEach(group.tasks) { task in
                Divider()
                taskView(task)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Theme.surfaceStroke, lineWidth: 1)
        )
    }

    private func taskView(_ task: ShiftTaskAdminModel.LibraryTaskRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    model.toggleTask(task.id)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        // Off (offline, read only): the box dims like All,
                        // None and Undo; the words stay readable.
                        Image(systemName: task.isChecked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(task.isChecked ? Theme.goldInk : Theme.textFaint)
                            .opacity(model.canEditDay ? 1 : 0.45)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: task.text)
                                .font(.system(size: 15, weight: .semibold, design: .rounded))
                                .foregroundStyle(model.canEditDay ? Theme.text : Theme.textMuted)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            if let mark = task.mark {
                                markLabel(mark)
                            }
                            let details = [task.timesLine, task.doneLine].compactMap { $0 }.filter { !$0.isEmpty }
                            if !details.isEmpty {
                                Text(verbatim: details.joined(separator: " · "))
                                    .font(.system(size: 12, weight: .medium, design: .rounded))
                                    .foregroundStyle(Theme.textMuted)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AdminRowButtonStyle())
                .disabled(!model.canEditDay)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(task.isChecked ? [.isSelected] : [])

                if task.showsOptions {
                    ShiftTaskPillButton(title: "Options") { model.openOptions(taskID: task.id) }
                        .accessibilityLabel("Options for \(task.text)")
                }
            }

            if task.isSkipped {
                skippedLine(task)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(markFill(task.mark))
    }

    private func markLabel(_ mark: ShiftTaskAdminModel.TickMark) -> some View {
        HStack(spacing: 4) {
            Image(systemName: mark == .add ? "plus.circle.fill" : "minus.circle.fill")
                .accessibilityHidden(true)
            Text(mark == .add ? "Will be added" : "Will be removed")
        }
        .font(.system(size: 12, weight: .heavy, design: .rounded))
        .foregroundStyle(mark == .add ? Theme.success : Theme.danger)
    }

    private func markFill(_ mark: ShiftTaskAdminModel.TickMark?) -> Color {
        switch mark {
        case .add: Theme.success.opacity(0.08)
        case .remove: Theme.danger.opacity(0.07)
        case nil: Theme.surface
        }
    }

    private func skippedLine(_ task: ShiftTaskAdminModel.LibraryTaskRow) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                skippedText
                Spacer(minLength: 8)
                skippedButtons(task)
            }
            VStack(alignment: .leading, spacing: 6) {
                skippedText
                HStack(spacing: 8) { skippedButtons(task) }
            }
        }
        .padding(.leading, 34)
    }

    private var skippedText: some View {
        Text(ShiftAdmin.skippedTodayLine)
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundStyle(Theme.textMuted)
    }

    @ViewBuilder
    private func skippedButtons(_ task: ShiftTaskAdminModel.LibraryTaskRow) -> some View {
        ShiftTaskPillButton(title: "Undo") { model.undoSkip(taskID: task.id) }
            .disabled(!model.canEditDay)
            .accessibilityLabel("Undo skip for \(task.text)")
        ShiftTaskPillButton(title: "Remove every day", destructive: true) { model.removeEveryDay(taskID: task.id) }
            .disabled(!model.canEditDay)
            .accessibilityLabel("Remove \(task.text) every day")
    }
}
