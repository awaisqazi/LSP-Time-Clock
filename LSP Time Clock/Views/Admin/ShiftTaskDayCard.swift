import SwiftUI

/// Shift Tasks, By day: "Assigned for Sunday, Dec 7", the count and
/// progress, then the day's rows in the server's order under "Opening
/// shift", "Every shift" and "Closing shift", each with Edit, and "Add
/// your own task". A past day shows its rows with no editing controls.
struct ShiftTaskDayCard: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        DashboardCard(model.dayHeading) {
            if !model.isDayLoaded {
                notLoaded
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.countLine)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.text)
                    if !model.progressLine.isEmpty {
                        Text(model.progressLine)
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                    }
                }

                if model.isPastDay {
                    ShiftTaskBanner(icon: "clock.arrow.circlepath", text: ShiftAdmin.pastDayLine, tint: Theme.tan)
                }

                ForEach(model.daySections) { section in
                    VStack(alignment: .leading, spacing: 0) {
                        ShiftTaskSmallHeading(text: section.title)
                            .padding(.bottom, 4)
                        ForEach(section.rows) { row in
                            rowView(row)
                            if row.id != section.rows.last?.id { Divider() }
                        }
                    }
                }

                if model.canEditDay {
                    ShiftTaskPillButton(title: "Add your own task", icon: "plus") {
                        model.openAddOwnTask()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var notLoaded: some View {
        if model.readOnlyLine == nil {
            HStack(spacing: 12) {
                ProgressView()
                Text("Loading the shift tasks")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
            }
            .frame(maxWidth: .infinity, minHeight: 80)
        } else {
            Text(ShiftAdmin.couldNotLoadLine)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textMuted)
        }
    }

    private func rowView(_ row: ShiftTaskAdminModel.DayRow) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: row.isDone ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(row.isDone ? Theme.success : Theme.textFaint)
                .accessibilityLabel(row.isDone ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.title)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if !row.facts.isEmpty {
                    Text(verbatim: row.facts)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.canEditDay {
                ShiftTaskPillButton(title: "Edit") { model.openEdit(row.id) }
                    .accessibilityLabel("Edit \(row.title)")
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, 10)
    }
}
