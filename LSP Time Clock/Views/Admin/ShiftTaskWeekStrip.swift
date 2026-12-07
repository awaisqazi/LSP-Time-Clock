import SwiftUI

/// Shift Tasks, By day: previous week, "Dec 7 to 13", next week, and the
/// seven day buttons with their task counts. Previous and next keep the
/// weekday; picking a day in another week loads that week (the model asks
/// first when ticks are waiting).
struct ShiftTaskWeekStrip: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        DashboardCard {
            HStack(spacing: 8) {
                arrow("chevron.left", label: "Previous week") { await model.previousWeek() }
                Text(model.weekLabel)
                    .font(.system(size: 17, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    // In the header row, not a row of its own under the
                    // days, so the card keeps its height.
                    .overlay(alignment: .trailing) {
                        if !model.isThisWeek { backToThisWeek }
                    }
                arrow("chevron.right", label: "Next week") { await model.nextWeek() }
            }

            HStack(spacing: 8) {
                ForEach(model.dayCells) { cell in
                    dayButton(cell)
                }
            }
        }
    }

    private var backToThisWeek: some View {
        Button {
            Task { await model.backToThisWeek() }
        } label: {
            Text("Back to this week")
                .font(.system(size: 15, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.goldInk)
                .underline()
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(AdminRowButtonStyle())
    }

    private func arrow(_ icon: String, label: String, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Theme.text)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Theme.surface))
                .overlay(Circle().stroke(Theme.surfaceStroke, lineWidth: 1.5))
                .contentShape(Circle())
        }
        .buttonStyle(AdminRowButtonStyle())
        .accessibilityLabel(label)
    }

    private func dayButton(_ cell: ShiftTaskAdminModel.DayCell) -> some View {
        let ink: Color = cell.isSelected ? .white : (cell.isToday ? Theme.goldInk : Theme.text)
        return Button {
            Task { await model.selectDay(cell.id) }
        } label: {
            VStack(spacing: 2) {
                Text(cell.label)
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(cell.number)
                    .font(.system(size: 22, weight: .black, design: .rounded))
                    .monospacedDigit()
                Text(countText(cell.count))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .opacity(0.8)
                    .frame(minHeight: 16)
            }
            .foregroundStyle(ink)
            .frame(maxWidth: .infinity, minHeight: 76)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(cell.isSelected ? Theme.text : Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(cell.isToday && !cell.isSelected ? Theme.goldInk : Theme.surfaceStroke,
                                    lineWidth: cell.isToday ? 2 : 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(AdminRowButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(cell))
        .accessibilityAddTraits(cell.isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func countText(_ count: Int?) -> String {
        guard let count else { return " " }
        return count == 1 ? "1 task" : "\(count) tasks"
    }

    private func accessibilityText(_ cell: ShiftTaskAdminModel.DayCell) -> String {
        var bits = [ShiftAdmin.longDay(cell.id, today: model.today)]
        if cell.isToday { bits.append("today") }
        if let count = cell.count { bits.append(count == 1 ? "1 task" : "\(count) tasks") }
        return bits.joined(separator: ", ")
    }
}
