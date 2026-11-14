import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Searchable, filterable employee roster. Top of the view holds quick
/// actions (Bulk Import, Badge Station, Download Template) that admins use
/// most frequently; the list below is the primary navigation surface.
struct AdminRosterView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @Query(sort: [SortDescriptor(\Employee.firstName), SortDescriptor(\Employee.lastName)])
    private var employees: [Employee]

    /// Search text and status filter live in `AdminSessionState` so they
    /// survive opening someone's profile (which replaces this whole view)
    /// and rotation.
    @Bindable private var session = AdminSessionState.shared
    @State private var showImporter = false
    @State private var searchOnOneRow = true
    @State private var rosterURL: URL?
    @State private var templateURL: URL?
    @FocusState private var searchFocused: Bool

    private var isCompact: Bool { hSizeClass == .compact }

    private var trimmedSearch: String {
        session.rosterSearch.trimmingCharacters(in: .whitespaces)
    }

    private var filtered: [Employee] {
        let q = trimmedSearch.lowercased()
        return employees
            .filter { emp in
                switch session.rosterFilter {
                case .active:   return emp.isActive
                case .inactive: return !emp.isActive
                case .all:      return true
                }
            }
            .filter { emp in
                guard !q.isEmpty else { return true }
                return emp.firstName.lowercased().contains(q) ||
                       emp.lastName.lowercased().contains(q) ||
                       emp.email.lowercased().contains(q) ||
                       emp.role.lowercased().contains(q) ||
                       emp.profileRole.displayName.lowercased().contains(q) ||
                       (emp.hasAssignedCard && emp.rfidTag.lowercased().contains(q))
            }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                quickActions
                searchAndFilter
                rosterList
            }
            .padding(isCompact ? 16 : 24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle("Roster")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let url = rosterURL {
                    ShareLink(item: url, preview: SharePreview(
                        "Roster.csv",
                        icon: Image(systemName: "doc.text")
                    )) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .task(id: rosterCacheKey) {
            rosterURL = makeRosterURL()
        }
        .task {
            templateURL = makeTemplateURL()
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.commaSeparatedText, .plainText, .text],
            allowsMultipleSelection: false
        ) { result in
            coordinator.setPresentingSystemModal(false)
            handleImport(result)
        }
    }

    // MARK: - Sections

    private var quickActions: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 220), spacing: 12)],
            spacing: 12
        ) {
            Button {
                coordinator.setPresentingSystemModal(true)
                showImporter = true
            } label: {
                actionCardLabel(
                    title: "Bulk Import CSV",
                    subtitle: "Pre-load names, then assign badges.",
                    icon: "tray.and.arrow.down.fill",
                    tint: Theme.goldInk
                )
            }
            .buttonStyle(.plain)

            Button {
                coordinator.go(to: .badgeStation())
            } label: {
                actionCardLabel(
                    title: "Badge Station",
                    subtitle: pendingBadgeSubtitle,
                    icon: "wave.3.right.circle.fill",
                    tint: Theme.success
                )
            }
            .buttonStyle(.plain)

            if let url = templateURL {
                ShareLink(item: url, preview: SharePreview(
                    "Staff Import Template",
                    icon: Image(systemName: "doc.text")
                )) {
                    actionCardLabel(
                        title: "Download Template",
                        subtitle: "Blank CSV with the right headers.",
                        icon: "doc.text",
                        tint: Theme.textMuted
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var pendingBadgeSubtitle: String {
        let n = employees.filter { $0.isActive && $0.isPendingOnboarding }.count
        return n == 0 ? "Scan, assign, or replace badges." : "\(n) waiting for a badge. Scan to assign."
    }

    /// One row on iPad (both orientations) so the list starts higher; the
    /// filter drops below the field only on compact widths.
    private var searchAndFilter: some View {
        let layout = searchOnOneRow
            ? AnyLayout(HStackLayout(spacing: 12))
            : AnyLayout(VStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.textFaint)
                    .accessibilityHidden(true)
                TextField("Name, email, job title, or badge", text: $session.rosterSearch)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.done)
                    .onSubmit { searchFocused = false }
                    .foregroundStyle(Theme.text)
                    .tint(Theme.goldInk)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Search staff")
                if !session.rosterSearch.isEmpty {
                    Button { session.rosterSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Theme.textFaint)
                            .adminHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .font(.system(size: 16, weight: .medium, design: .rounded))
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(searchFocused ? Theme.goldInk : Theme.surfaceStroke, lineWidth: 1.5)
                    )
            )

            Picker("Status", selection: $session.rosterFilter) {
                ForEach(RosterStatusFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(maxWidth: searchOnOneRow ? 300 : .infinity)
        }
        // Width only (the keyboard changes height, never width), so the
        // row can't re-flow while someone is typing.
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width >= 640
        } action: { wide in
            searchOnOneRow = wide
        }
    }

    private var listTitle: String {
        let n = filtered.count
        let noun = n == 1 ? "person" : "people"
        switch session.rosterFilter {
        case .active:   return "\(n) active \(noun)"
        case .inactive: return "\(n) inactive \(noun)"
        case .all:      return "\(n) \(noun)"
        }
    }

    private var rosterList: some View {
        DashboardCard(listTitle) {
            if filtered.isEmpty {
                emptyState
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(filtered) { emp in
                        Button {
                            coordinator.go(to: .adminEmployeeDetail(employeeID: emp.id))
                        } label: {
                            employeeRow(emp)
                        }
                        .buttonStyle(AdminRowButtonStyle())
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if employees.isEmpty {
            AdminEmptyState(
                icon: "person.2.badge.plus",
                title: "No staff yet",
                message: "Import a CSV or add people in Badge Station."
            )
        } else if !trimmedSearch.isEmpty {
            AdminEmptyState(
                icon: "magnifyingglass",
                title: "No matches for “\(trimmedSearch)”",
                message: session.rosterFilter == .all ? nil : "Only \(session.rosterFilter.rawValue.lowercased()) staff are shown.",
                actionTitle: session.rosterFilter == .all ? "Clear search" : "Search everyone",
                action: {
                    if session.rosterFilter == .all {
                        session.rosterSearch = ""
                    } else {
                        session.rosterFilter = .all
                    }
                }
            )
        } else {
            AdminEmptyState(
                icon: "person.crop.circle.badge.questionmark",
                title: session.rosterFilter == .inactive ? "Nobody is inactive" : "Nobody here",
                message: nil
            )
        }
    }

    private func employeeRow(_ employee: Employee) -> some View {
        HStack(spacing: 14) {
            EmployeeAvatar(employee: employee, size: 48)
                .opacity(employee.isActive ? 1 : 0.55)

            VStack(alignment: .leading, spacing: 3) {
                Text(employee.displayName)
                    .font(.system(size: 16, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(subtitle(for: employee))
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            statusBadge(employee)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.textFaint)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens their profile.")
    }

    /// "Coordinator · Front desk lead · name@example.com" — classification
    /// first, then the free-text job title, then email.
    private func subtitle(for employee: Employee) -> String {
        var parts = [employee.profileRole.displayName]
        if !employee.role.isEmpty { parts.append(employee.role) }
        if !employee.email.isEmpty { parts.append(employee.email) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func statusBadge(_ employee: Employee) -> some View {
        if !employee.isActive {
            AdminStatusBadge(text: "INACTIVE", ink: Theme.textMuted, fill: Theme.textFaint.opacity(0.15))
        } else if employee.isPendingOnboarding {
            AdminStatusBadge(text: "NO BADGE", ink: Theme.goldInk, fill: Theme.gold.opacity(0.22))
        } else if employee.isCurrentlyClockedIn {
            AdminStatusBadge(text: "IN", ink: Theme.success, fill: Theme.success.opacity(0.15))
        } else {
            AdminStatusBadge(text: "OUT", ink: Theme.textMuted, fill: Theme.tan.opacity(0.2))
        }
    }

    private func actionCardLabel(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 46, height: 46)
                .background(Circle().fill(tint.opacity(0.18)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(subtitle)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Theme.surfaceStroke, lineWidth: 1)
                )
                .shadow(color: Theme.tan.opacity(0.12), radius: 10, y: 4)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Roster CSV cache key

    /// Drives `.task(id:)` regeneration. We hash the bits the export
    /// actually depends on so renames / reactivations / card changes all
    /// invalidate the cached file.
    private var rosterCacheKey: Int {
        var hasher = Hasher()
        for emp in employees {
            hasher.combine(emp.id)
            hasher.combine(emp.firstName)
            hasher.combine(emp.lastName)
            hasher.combine(emp.email)
            hasher.combine(emp.rfidTag)
            hasher.combine(emp.pin)
            hasher.combine(emp.role)
            hasher.combine(emp.isActive)
        }
        return hasher.finalize()
    }

    private func makeRosterURL() -> URL? {
        let csv = CSVExporter.rosterCSV(employees)
        let stamp = timestamp()
        return try? CSVExporter.writeToTempFile(csv, fileName: "LSP-Roster-\(stamp).csv")
    }

    private func makeTemplateURL() -> URL? {
        let csv = CSVExporter.bulkImportTemplate()
        return try? CSVExporter.writeToTempFile(csv, fileName: "LSP-Staff-Import-Template.csv")
    }

    // MARK: - Bulk import

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            Feedback.error()
            coordinator.showToast("Import failed: \(error.localizedDescription)", style: .error)
        case .success(let urls):
            guard let url = urls.first else { return }
            importCSV(at: url)
        }
    }

    private func importCSV(at url: URL) {
        let needsAccess = url.startAccessingSecurityScopedResource()
        defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }

        let result: IngestResult
        do {
            let text = try readCSVText(at: url)
            let rows = try CSVExporter.parseImport(text)
            result = try ingest(rows: rows)
        } catch {
            Feedback.error()
            coordinator.showToast(error.localizedDescription, style: .error)
            return
        }

        if result.created == 0 && result.skipped == 0 {
            coordinator.showToast("CSV had no valid rows.", style: .warning)
            Feedback.warning()
            return
        }

        var parts: [String] = []
        if result.created > 0 { parts.append("\(result.created) added") }
        if result.skipped > 0 { parts.append("\(result.skipped) skipped") }
        if result.badgesAssigned > 0 {
            parts.append("\(result.badgesAssigned) badge\(result.badgesAssigned == 1 ? "" : "s") assigned")
        }
        if result.badgeConflicts > 0 {
            parts.append("\(result.badgeConflicts) badge conflict\(result.badgeConflicts == 1 ? "" : "s") left pending")
        }
        let style: AppCoordinator.ToastMessage.Style = result.badgeConflicts > 0 ? .warning : .success
        coordinator.showToast(parts.joined(separator: " · "), style: style, duration: 5)
        if result.badgeConflicts > 0 { Feedback.warning() } else { Feedback.success() }

        if result.created > 0 {
            coordinator.go(to: .badgeStation())
        }
    }

    private struct IngestResult {
        var created = 0
        var skipped = 0
        var badgesAssigned = 0
        var badgeConflicts = 0
    }

    /// Match on email (case-insensitive) and skip anyone already on the
    /// roster — existing people are never modified by an import. New rows
    /// honour the optional Classification / Status / RFID columns. A badge
    /// is only assigned when nobody (including an earlier row in the same
    /// file) already holds it; otherwise the person is created pending and
    /// counted as a conflict for Badge Station to sort out.
    private func ingest(rows: [CSVExporter.ImportRow]) throws -> IngestResult {
        var result = IngestResult()
        var seenEmails: Set<String> = []

        let existing = try modelContext.fetch(FetchDescriptor<Employee>())
        let existingEmails = Set(existing.map { EmployeeLookup.normalizedEmail($0.email) })
        var takenTags = Set(existing.map(\.rfidTag))

        for row in rows {
            let email = EmployeeLookup.normalizedEmail(row.email)
            guard !email.isEmpty, !seenEmails.contains(email) else {
                result.skipped += 1
                continue
            }
            seenEmails.insert(email)

            if existingEmails.contains(email) {
                result.skipped += 1
                continue
            }

            var tag = Employee.makePendingTag()
            if let wanted = row.rfidTag {
                if takenTags.contains(wanted) {
                    result.badgeConflicts += 1
                } else {
                    tag = wanted
                    takenTags.insert(wanted)
                    result.badgesAssigned += 1
                }
            }

            let employee = Employee(
                rfidTag: tag,
                firstName: row.firstName,
                lastName: row.lastName,
                email: email,
                photoFileName: "",
                isActive: row.isActive ?? true,
                profileRole: row.classification ?? .instructor
            )
            modelContext.insert(employee)
            employee.markDirty()
            result.created += 1
        }

        if result.created > 0 {
            do {
                try modelContext.save()
            } catch {
                // Nothing from this file was persisted; don't leave the
                // half-inserted rows sitting in the context.
                modelContext.rollback()
                throw error
            }
        }
        return result
    }

    private func readCSVText(at url: URL) throws -> String {
        var used = String.Encoding.utf8
        if let detected = try? String(contentsOf: url, usedEncoding: &used) {
            return detected
        }
        for encoding: String.Encoding in [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, .windowsCP1252, .isoLatin1] {
            if let s = try? String(contentsOf: url, encoding: encoding) {
                return s
            }
        }
        let data = try Data(contentsOf: url)
        return String(decoding: data, as: UTF8.self)
    }

    private func timestamp() -> String {
        AdminDateFormat.fileStamp.string(from: Date())
    }
}
