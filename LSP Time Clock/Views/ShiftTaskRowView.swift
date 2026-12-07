import SwiftUI

/// One read-only task line: a check mark that is not a button, the text,
/// its time, room and note, and who did it once done. Shared by the idle
/// screen's full list and the coordinator clock-in card.
struct ShiftTaskRowView: View {
    @Environment(\.kioskTheme) private var theme

    let row: ShiftTaskRow
    var compact = false
    /// Quieter text, for the "If you are closing" rows at clock-in.
    var quiet = false

    var body: some View {
        let p = theme.palette
        let detail = ShiftTasks.detailLine(row.task)
        let doneLine: String? = if let done = row.done { ShiftTasksCard.doneLabel(done) } else { nil }
        let textSize: CGFloat = compact ? 16 : 18
        let detailSize: CGFloat = compact ? 13 : 15

        HStack(alignment: .top, spacing: compact ? 10 : 14) {
            Image(systemName: row.isDone ? "checkmark.circle.fill" : "circle")
                .font(.system(size: compact ? 22 : 26, weight: .semibold))
                .foregroundStyle(row.isDone ? p.checkOn : p.checkOff)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.task.text)
                    .font(theme.type.body(textSize, weight: .semibold))
                    .foregroundStyle(quiet ? p.textMuted : p.text)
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
        .padding(.vertical, compact ? 10 : 12)
        .padding(.horizontal, compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(p.chipFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(p.chipStroke, lineWidth: 1.5)
                )
        )
        .opacity(quiet ? 0.85 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([row.task.text, detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(doneLine ?? "Not done")
    }
}

/// Small section heading inside a task list ("Opening", "Every shift").
struct ShiftTaskSectionHeading: View {
    @Environment(\.kioskTheme) private var theme

    let title: String
    var compact = false

    var body: some View {
        Text(title)
            .font(theme.type.title(compact ? 14 : 16))
            .foregroundStyle(theme.palette.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Solid surface card with the hairline stroke, tighter than `.card()`, for
/// panels that sit on the welcome photo or in a busy column.
struct ShiftTasksPanelBackground: ViewModifier {
    @Environment(\.kioskTheme) private var theme
    var padding: CGFloat
    var cornerRadius: CGFloat = 22

    func body(content: Content) -> some View {
        let p = theme.palette
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(p.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(p.surfaceStroke, lineWidth: 1)
                    )
                    .shadow(color: p.cardShadow, radius: 16, y: 5)
            )
    }
}
