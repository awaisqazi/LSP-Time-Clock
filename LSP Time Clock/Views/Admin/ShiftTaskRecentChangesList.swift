import SwiftUI

/// Shift Tasks, Recent changes: the newest entries of the change log, read
/// only, with "Show older" paging back. Who, what and when in plain words;
/// no before and after detail in the first build.
struct ShiftTaskRecentChangesList: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        DashboardCard {
            switch model.historyState {
            case .idle, .loading:
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Loading the recent changes")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            case .failed(let line):
                AdminEmptyState(icon: "exclamationmark.triangle", title: line, actionTitle: "Try again") {
                    Task { await model.loadHistory() }
                }
            case .loaded:
                let rows = model.historyRows
                if rows.isEmpty {
                    AdminEmptyState(icon: "clock.arrow.circlepath", title: "No changes yet.")
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            rowView(row)
                            if row.id != rows.last?.id { Divider() }
                        }
                    }
                    if model.hasOlderHistory {
                        HStack {
                            Spacer()
                            if model.isLoadingOlderHistory {
                                ProgressView().frame(minHeight: 44)
                            } else {
                                ShiftTaskPillButton(title: "Show older") {
                                    Task { await model.showOlderHistory() }
                                }
                            }
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    private func rowView(_ row: ShiftAdmin.HistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.sentence)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: [row.when, row.place].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.textMuted)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}
