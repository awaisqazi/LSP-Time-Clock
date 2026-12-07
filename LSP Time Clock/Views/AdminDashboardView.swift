import SwiftUI
import SwiftData

/// iPadOS-first management hub. Uses `NavigationSplitView` so the layout
/// shows a persistent sidebar on iPad and gracefully collapses to a
/// push-stack on iPhone. The sidebar is the source of truth for which
/// section is visible; sub-views live in dedicated files under `Admin/`.
struct AdminDashboardView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext

    @Query(sort: [SortDescriptor(\Employee.firstName), SortDescriptor(\Employee.lastName)])
    private var employees: [Employee]

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Starts collapsed: in portrait the content gets the full width (and
    /// coming back from a profile doesn't re-open the sidebar); the first
    /// geometry pass switches landscape to `.all`.
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    /// Resolved from the real window geometry (both iPad orientations
    /// report a regular size class). `nil` until the first layout pass.
    @State private var layoutMode: LayoutMode?

    // iOS requires `List(selection:)` for single-selection to bind to an
    // Optional value. We treat `nil` as "fall back to Overview" downstream.
    // The value lives on the coordinator so it survives full-screen detours
    // (employee detail, Badge Station) that rebuild this view.
    private var section: Binding<AdminSection?> {
        Binding(
            get: { coordinator.adminSection },
            set: { newValue in
                // Shift Tasks asks first when ticks are waiting.
                AdminLeaveGuard.shared.leave(asks: newValue != coordinator.adminSection) {
                coordinator.adminSection = newValue
                // Portrait shows the sidebar as an overlay; picking a
                // section should reveal it rather than leave the overlay up.
                if layoutMode != .landscape {
                    withAnimation { columnVisibility = .detailOnly }
                }
                }
            }
        )
    }

    /// Active staff still waiting for a badge. Deactivated people are left
    /// out — nobody needs to hand them a card.
    private var pendingCount: Int {
        employees.filter { $0.isActive && $0.isPendingOnboarding }.count
    }

    var body: some View {
        // Landscape: sidebar + detail side by side, sidebar pinned (no
        // toggle). Portrait: the detail gets the full 820 pt width and the
        // sidebar slides over it from the toolbar's sidebar button, then
        // tucks away again once a section is picked.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 340)
                .toolbar(removing: layoutMode == .landscape ? .sidebarToggle : nil)
        } detail: {
            NavigationStack {
                detail
            }
        }
        .navigationSplitViewStyle(.automatic)
        // Geometry changes (rotation, Stage Manager resize) trigger a
        // re-check, but the shape is read from the *window*: the on-screen
        // keyboard shrinks the content to 820 x ~810, which would read as
        // "landscape" and pop the sidebar open mid-search.
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            applyLayout(for: Self.windowSize(fallback: size))
        }
        // Gold-ink tint: toolbar buttons, back buttons, date pickers and
        // the sidebar selection all draw their text in the tint colour, and
        // brand gold is ~1.7:1 on white.
        .tint(Theme.goldInk)
        .preferredColorScheme(.light)    }

    /// The app window's size, which (unlike the SwiftUI container) is not
    /// reduced by the on-screen keyboard.
    private static func windowSize(fallback: CGSize) -> CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let bounds = scene?.keyWindow?.bounds, bounds.width > 0, bounds.height > 0 else {
            return fallback
        }
        return bounds.size
    }

    private func applyLayout(for size: CGSize) {
        let newMode = LayoutMode.resolve(size: size, horizontalSizeClass: horizontalSizeClass)
        guard newMode != layoutMode else { return }
        layoutMode = newMode
        switch newMode {
        case .landscape:
            columnVisibility = .all
        case .portrait:
            // Entering portrait (first appearance or a rotation) starts with
            // the content; the sidebar is one tap away in the toolbar.
            columnVisibility = .detailOnly
        case .compact:
            break
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        // Selection binding + NavigationLink(value:) is the documented
        // pattern Apple recommends for NavigationSplitView sidebars (WWDC22
        // "The SwiftUI cookbook for navigation"). Plain Label.tag(_) rows
        // *can* fail to register taps depending on listStyle — using
        // NavigationLink with a matching value is the bulletproof form.
        List(selection: section) {
            if pendingCount > 0 {
                Section {
                    Button {
                        AdminLeaveGuard.shared.leave { coordinator.go(to: .badgeStation()) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.badge.exclamationmark")
                                .font(.system(size: 18, weight: .bold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(pendingCount) need\(pendingCount == 1 ? "s" : "") a badge")
                                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                                Text("Open Badge Station")
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                                    .foregroundStyle(Theme.text.opacity(0.7))
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundStyle(Theme.text)
                        .padding(.vertical, 6)
                    }
                    .listRowBackground(Theme.gold.opacity(0.18))
                }
            }

            Section("Studio") {
                ForEach(AdminSection.allCases) { sec in
                    NavigationLink(value: sec) {
                        Label(sec.title, systemImage: sec.icon)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Admin")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    AdminLeaveGuard.shared.leave {
                    AdminSessionState.shared.reset()
                    coordinator.goHome()
                    }
                } label: {
                    Label("Lock", systemImage: "lock.fill")
                }
                .accessibilityLabel("Lock admin")
                .accessibilityHint("Returns to the time clock.")
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        switch coordinator.adminSection ?? .overview {
        case .overview:   AdminOverviewView(switchTo: { coordinator.adminSection = $0 })
        case .roster:     AdminRosterView()
        case .timesheets: AdminTimesheetsView()
        case .shiftTasks: AdminShiftTasksView()
        case .audit:      AdminAuditView()
        case .sync:       AdminSyncView()
        case .appearance: AdminAppearanceView()
        }
    }
}

enum AdminSection: String, CaseIterable, Identifiable, Hashable {
    case overview
    case roster
    case timesheets
    case shiftTasks
    case audit
    case sync
    case appearance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview:   "Overview"
        case .roster:     "Roster"
        case .timesheets: "Timesheets"
        case .shiftTasks: "Shift Tasks"
        case .audit:      "Audit"
        case .sync:       "Cloud Sync"
        case .appearance: "Appearance"
        }
    }

    var icon: String {
        switch self {
        case .overview:   "square.grid.2x2.fill"
        case .roster:     "person.2.fill"
        case .timesheets: "calendar"
        case .shiftTasks: "checklist"
        case .audit:      "exclamationmark.triangle.fill"
        case .sync:       "arrow.triangle.2.circlepath.icloud"
        case .appearance: "paintpalette.fill"
        }
    }
}

// MARK: - Shared building blocks used across admin sections

struct DashboardCard<Content: View>: View {
    var title: String?
    var trailing: AnyView?
    var content: Content

    init(_ title: String? = nil, trailing: AnyView? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.trailing = trailing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if title != nil || trailing != nil {
                HStack {
                    if let title {
                        Text(title)
                            .font(.system(size: 16, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.text)
                    }
                    Spacer()
                    if let trailing { trailing }
                }
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Theme.surfaceStroke, lineWidth: 1)
                )
                .shadow(color: Theme.tan.opacity(0.12), radius: 14, y: 5)
        )
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    let icon: String
    var tint: Color = Theme.gold

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(tint)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(tint.opacity(0.15)))
                Spacer()
            }
            Text(value)
                .font(.system(size: 32, weight: .black, design: .rounded))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Text(title.uppercased())
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(1.5)
                .foregroundStyle(Theme.textFaint)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Theme.surfaceStroke, lineWidth: 1)
                )
                .shadow(color: Theme.tan.opacity(0.10), radius: 10, y: 4)
        )
    }
}

/// Circular staff photo with an initials fallback. The photo is a cached,
/// off-main-thread thumbnail (`AvatarThumbnailCache`), so long lists and the
/// 30-second Overview ticker never re-decode full-size JPEGs in `body`.
struct EmployeeAvatar: View {
    let employee: Employee
    var size: CGFloat = 40

    @State private var image: UIImage?

    var body: some View {
        let fileName = employee.photoFileName
        let pixel = AvatarThumbnailCache.pixelBucket(forPointSize: size)
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Circle().fill(Theme.tan.opacity(0.18))
                Text(initials)
                    .font(.system(size: size * 0.36, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: "\(fileName)@\(Int(pixel))") {
            guard !fileName.isEmpty else { image = nil; return }
            if let hit = AvatarThumbnailCache.cached(fileName, maxPixel: pixel) {
                image = hit
                return
            }
            image = await AvatarThumbnailCache.load(fileName, maxPixel: pixel)
        }
    }

    private var initials: String {
        let f = employee.firstName.first.map(String.init) ?? ""
        let l = employee.lastName.first.map(String.init) ?? ""
        let combined = (f + l).uppercased()
        return combined.isEmpty ? "?" : combined
    }
}

/// Pretty-print a `TimeInterval` as `Hh Mm` for the dashboard.
enum DurationFormat {
    static func short(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int(seconds / 60))
        let h = totalMinutes / 60
        let m = totalMinutes % 60
        if h == 0 { return "\(m)m" }
        if m == 0 { return "\(h)h" }
        return "\(h)h \(m)m"
    }
}
