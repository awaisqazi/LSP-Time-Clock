import SwiftUI

/// Shift Tasks, Repeating tasks: "Every day", then each weekly pattern in
/// weekday order. Each row has Edit (every change here applies to every
/// day it repeats) and one "Bring back Mon, Dec 7" per skipped day from
/// today on. A task whose manual task is gone has only Remove.
struct ShiftTaskRepeatingList: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        let groups = model.repeatingGroups
        if groups.isEmpty {
            DashboardCard {
                AdminEmptyState(icon: "repeat", title: ShiftAdmin.emptyRepeatingLine)
            }
        } else {
            ForEach(groups) { group in
                DashboardCard(group.label) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(group.items) { item in
                            itemView(item)
                            if item.id != group.items.last?.id { Divider() }
                        }
                    }
                }
            }
        }
    }

    private func itemView(_ item: ShiftAdmin.RepeatingItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.room.isEmpty ? item.title : "\(item.title) · \(item.room)")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(item.gone ? Theme.textMuted : Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if item.gone {
                        Text(ShiftAdmin.goneTaskLine)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !item.facts.isEmpty {
                        Text(verbatim: item.facts)
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if model.canEdit {
                    if item.gone {
                        ShiftTaskPillButton(title: "Remove", destructive: true) { model.removeGoneTask(item.id) }
                            .accessibilityLabel("Remove \(item.title)")
                    } else {
                        ShiftTaskPillButton(title: "Edit") { model.openRepeatingEdit(item.id) }
                            .accessibilityLabel("Edit \(item.title)")
                    }
                }
            }

            if !item.skips.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ShiftTaskSmallHeading(text: "Skipped on")
                    FlowRow(spacing: 8) {
                        ForEach(item.skips, id: \.self) { date in
                            if model.canEdit {
                                ShiftTaskPillButton(title: ShiftAdmin.bringBackLabel(date, today: model.today),
                                                    icon: "arrow.uturn.backward") {
                                    model.bringBack(item.id, date: date)
                                }
                            } else {
                                Text(ShiftAdmin.shortDay(date, today: model.today))
                                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Theme.textMuted)
                                    .frame(minHeight: 32)
                            }
                        }
                    }
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, 12)
    }
}

/// Lays its children out left to right and wraps to a new line when the
/// width runs out (for the "Bring back" buttons).
struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += lineHeight + spacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(widest, width), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += lineHeight + spacing
                x = bounds.minX
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
