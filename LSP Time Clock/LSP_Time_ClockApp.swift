//
//  LSP_Time_ClockApp.swift
//  LSP Time Clock
//

import SwiftUI
import SwiftData

@main
struct LSP_Time_ClockApp: App {
    @State private var coordinator: AppCoordinator
    @State private var syncEngine: SyncEngine
    /// Per-device kiosk look and welcome-screen behaviour (Admin › Appearance).
    @State private var kioskSettings = KioskSettings()
    @Environment(\.scenePhase) private var scenePhase

    private let sharedModelContainer: ModelContainer
    private let isRunningSyncSelfTest: Bool

    init() {
        // Public Sans for the Mural Park kiosk theme. Falls back to the
        // system font if the bundled file can't be registered.
        BrandFonts.register()

        #if DEBUG
        // `-runSyncSelfTest`: run the sync self-test against an in-memory
        // store and a scripted fake server, print the results, and exit.
        // The real store, Keychain items, settings and network are never
        // touched in this mode. Compiled out of Release builds.
        if ProcessInfo.processInfo.arguments.contains("-runSyncSelfTest") {
            let container = SyncSelfTest.makeInMemoryContainer()
            sharedModelContainer = container
            isRunningSyncSelfTest = true
            _coordinator = State(initialValue: AppCoordinator())
            _syncEngine = State(initialValue: SyncSelfTest.makeInertEngine(container: container))
            return
        }
        // `-shiftTasksDemo`: the normal kiosk on an in-memory store with an
        // inert, unconfigured engine (no network, Keychain or real store),
        // the demo roster and an invented shift-task plan for today.
        if ShiftTasksDemo.isActive {
            let container = SyncSelfTest.makeInMemoryContainer()
            sharedModelContainer = container
            isRunningSyncSelfTest = false
            let coordinator = AppCoordinator()
            let engine = SyncSelfTest.makeInertEngine(container: container)
            ShiftTasksDemo.install(in: container, engine: engine)
            coordinator.onReturnHome = { [weak engine] in
                engine?.requestSync()
            }
            _coordinator = State(initialValue: coordinator)
            _syncEngine = State(initialValue: engine)
            return
        }
        #endif
        isRunningSyncSelfTest = false

        let schema = Schema([
            Employee.self,
            PunchLog.self,
            PendingDeletion.self,
            KioskMessage.self,
            MessageReceipt.self,
            ShiftSignoff.self,
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        let container: ModelContainer
        do {
            container = try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
        sharedModelContainer = container

        let coordinator = AppCoordinator()
        let engine = SyncEngine(container: container)
        // Returning to the Idle screen is the cheapest natural moment to
        // sync: nobody is mid-punch, and it happens after every single
        // interaction the kiosk supports. Debounced inside the engine.
        coordinator.onReturnHome = { [weak engine] in
            engine?.requestSync()
        }

        _coordinator = State(initialValue: coordinator)
        _syncEngine = State(initialValue: engine)
    }

    var body: some Scene {
        WindowGroup {
            if isRunningSyncSelfTest {
                selfTestScreen
            } else {
                ContentView()
                    .environment(coordinator)
                    .environment(syncEngine)
                    .environment(kioskSettings)
                    .task {
                        // Launch sync: un-debounced so a kiosk that was
                        // rebooted after an offline stretch uploads
                        // immediately. The engine owns the run task.
                        syncEngine.requestSync(minInterval: 0)
                    }
            }
        }
        .modelContainer(sharedModelContainer)
        .onChange(of: scenePhase) { _, phase in
            // iPad woke / app came back to the foreground: catch up
            // (debounced inside the engine; coalesces with the launch run).
            if phase == .active, !isRunningSyncSelfTest {
                syncEngine.sceneDidBecomeActive()
            }
        }
    }

    @ViewBuilder
    private var selfTestScreen: some View {
        #if DEBUG
        Text("Running sync self-test…")
            .font(.system(size: 20, weight: .semibold, design: .rounded))
            .task {
                let result = await SyncSelfTest.runAll()
                exit(result.failed == 0 ? 0 : 1)
            }
        #else
        EmptyView()
        #endif
    }
}
