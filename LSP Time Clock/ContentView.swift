import SwiftUI
import SwiftData

struct ContentView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(KioskSettings.self) private var kioskSettings
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    @Environment(\.modelContext) private var modelContext
    #endif

    var body: some View {
        let theme = activeTheme
        ZStack {
            screen
                .id(modeKey(coordinator.mode))
                .transition(.opacity.combined(with: .scale(scale: 0.98)))

            toastOverlay
        }
        .environment(\.kioskTheme, theme)
        // Kiosk screens on the green Mural Park ground want light status-bar
        // content; admin and Classic stay light as before.
        .preferredColorScheme(theme.colorScheme)
        .animation(.easeInOut(duration: 0.25), value: modeKey(coordinator.mode))
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: coordinator.toast?.id)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: scenePhase) { _, phase in
            coordinator.handleScenePhaseChange(phase)
        }
        #if DEBUG
        .task {
            // Simulator/test seeding — only with `-seedDemoRoster`, only
            // into an empty store, never in Release builds.
            // `-shiftTasksDemo` seeds its own in-memory store at launch.
            if !ShiftTasksDemo.isActive {
                DemoRosterSeeder.seedIfRequested(in: modelContext)
            }
            seedDemoMessagesIfRequested()
            // Simulator automation can't deliver a fast triple-tap on the
            // logo, so tests may jump straight to the (real) PIN screen.
            if ProcessInfo.processInfo.arguments.contains(DemoRosterSeeder.openAdminPINArgument) {
                coordinator.go(to: .adminPIN)
            }
            // `-shiftTasksAdminDemo <mode>`: straight into the admin area on
            // Shift Tasks, on the in-memory demo stand-in. No PIN typing.
            if ShiftTaskAdminDemo.isActive {
                coordinator.adminSection = .shiftTasks
                coordinator.go(to: .admin)
            }
        }
        #endif
    }

    #if DEBUG
    /// `-seedDemoMessages`: two long studio-wide announcements for checking
    /// the welcome banner and announcement cards in the simulator. Only
    /// into a store with no announcements, and only when cloud sync is off
    /// (or in `-shiftTasksDemo`, whose store is in memory and whose engine
    /// is inert), so nothing fake can ever reach the portal.
    private func seedDemoMessagesIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-seedDemoMessages"),
              ShiftTasksDemo.isActive || !SupabaseConfig.isConfigured,
              ((try? modelContext.fetchCount(FetchDescriptor<KioskMessage>())) ?? 0) == 0
        else { return }
        let samples = [
            ("Welcome to Mural Park", "Doors open 30 minutes before the first class. Please badge in at the front desk before heading to your room, and badge out before you leave the building for the day."),
            ("New sound system", "The new speakers are paired to the iPad in each room. Ask a coordinator if anything won't connect, and please leave the volume knob at the marked level when you finish."),
        ]
        for (index, sample) in samples.enumerated() {
            modelContext.insert(KioskMessage(
                id: UUID(), title: sample.0, body: sample.1, audience: .all,
                targetEmployeeID: nil, startsOn: nil, endsOn: nil,
                isActive: true, sortOrder: index
            ))
        }
        try? modelContext.save()
    }
    #endif

    /// The kiosk theme applies to the staff-facing screens only (welcome,
    /// scan, verification, success, registration, the admin PIN pad and the
    /// toast over them). Admin and Badge Station keep the light look.
    private var activeTheme: KioskTheme {
        switch coordinator.mode {
        case .idle, .scanning, .registering, .verifying, .punchSuccess, .adminPIN:
            kioskSettings.theme
        case .admin, .adminEmployeeDetail, .badgeStation:
            .classic
        }
    }

    @ViewBuilder
    private var screen: some View {
        switch coordinator.mode {
        case .idle:
            IdleView()
        case .scanning(let purpose):
            ScanView(purpose: purpose)
        case .registering(let rfid):
            RegistrationView(rfidTag: rfid)
        case .verifying(let id, let missed):
            VerificationView(employeeID: id, missedPunchFrom: missed)
        case .punchSuccess(let name, let didClockIn, let employeeID, let punchID):
            PunchSuccessView(
                name: name,
                didClockIn: didClockIn,
                employeeID: employeeID,
                punchID: punchID
            )
        case .adminPIN:
            AdminPINView()
        case .admin:
            AdminDashboardView()
        case .adminEmployeeDetail(let id):
            EmployeeDetailView(employeeID: id)
        case .badgeStation(let focus, let returnTo):
            BadgeStationView(focusEmployeeID: focus, returnTo: returnTo)
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = coordinator.toast {
            VStack {
                Spacer()
                KioskToastView(toast: toast)
                    .padding(.bottom, 40)
                    .padding(.horizontal, 32)
            }
            .id(toast.id)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .allowsHitTesting(false)
        }
    }

    private func modeKey(_ mode: AppMode) -> String {
        switch mode {
        case .idle: "idle"
        case .scanning(let p):
            switch p {
            case .punch: "scan.punch"
            }
        case .registering(let tag): "register.\(tag)"
        case .verifying(let id, let d): "verify.\(id).\(d?.timeIntervalSince1970 ?? 0)"
        case .punchSuccess(let n, let inOut, _, let punchID): "success.\(n).\(inOut).\(punchID?.uuidString ?? "-")"
        case .adminPIN: "adminPIN"
        case .admin: "admin"
        case .adminEmployeeDetail(let id): "admin.detail.\(id)"
        case .badgeStation(let focus, _): "badgeStation.\(focus?.uuidString ?? "-")"
        }
    }
}

#Preview {
    let container = try! ModelContainer(
        for: Employee.self, PunchLog.self, PendingDeletion.self, KioskMessage.self, MessageReceipt.self, ShiftSignoff.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    ContentView()
        .environment(AppCoordinator())
        .environment(SyncEngine(container: container))
        .environment(KioskSettings())
        .modelContainer(container)
}
