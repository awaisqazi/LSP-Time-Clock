#if DEBUG
import Foundation
import SwiftData

/// Debug-only: `-shiftTasksDemo` runs the normal kiosk against an in-memory
/// store and an inert, unconfigured sync engine (no network, no Keychain,
/// the real store untouched), seeds the demo roster and loads an invented
/// shift-task plan for today. This is how the checklist screens get checked
/// in the simulator without the studio's sign-in. Badge in as the demo
/// coordinator by typing `0010741377` and Return.
///
/// Every name is invented. Compiled out of Release builds.
@MainActor
enum ShiftTasksDemo {
    static let launchArgument = "-shiftTasksDemo"
    /// Bea Castellano, a coordinator in `DemoRosterSeeder`.
    static let coordinatorTag = "0010741377"
    /// Frida Ortega, a coordinator seeded already on the clock, with one
    /// task the iPad ticked earlier: badge her in to see a mid-shift save
    /// that can be taken back.
    static let openCoordinatorTag = "0010743411"

    static var isActive: Bool {
        ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    /// Seeds the roster into `container` and gives `engine` the demo plan.
    static func install(in container: ModelContainer, engine: SyncEngine) {
        let context = container.mainContext
        DemoRosterSeeder.seedForShiftTasksDemo(in: context)
        let coordinatorID = EmployeeLookup.byRFID(coordinatorTag, in: context)?.id
        let now = Date()
        var openPunch: PunchLog?
        if let frida = EmployeeLookup.byRFID(openCoordinatorTag, in: context), !frida.isCurrentlyClockedIn {
            // Two hours ago, never before the studio's midnight.
            let startOfDay = ShiftTasks.chicagoCalendar.startOfDay(for: now)
            let clockIn = min(now, max(startOfDay.addingTimeInterval(120), now.addingTimeInterval(-2 * 3600)))
            let punch = PunchLog(employee: frida, clockInTime: clockIn, shiftRole: .coordinator, scheduledClasses: 0)
            context.insert(punch)
            frida.isCurrentlyClockedIn = true
            try? context.save()
            openPunch = punch
        }
        engine.shiftPlan = plan(now: now, coordinatorID: coordinatorID,
                                openCoordinatorID: openPunch?.employee?.id, openPunchID: openPunch?.id)
        print("[ShiftTasksDemo] Demo plan loaded for \(ShiftTasks.chicagoDay(Date())).")
    }

    /// About ten shared tasks across opening, every shift and closing (two
    /// with times, one with a note, one long enough to wrap), three already
    /// done by invented short names, and one personal task for
    /// `coordinatorID`. With `openPunchID`, one more personal task for
    /// `openCoordinatorID`, ticked earlier on the iPad on that punch (its
    /// run's `kioskTicked`), so the mid-shift screen has a tick to take
    /// back. Personal tasks are not on the idle panel, so it still reads
    /// 3 of 10.
    nonisolated static func plan(now: Date = Date(), coordinatorID: UUID?,
                                 openCoordinatorID: UUID? = nil, openPunchID: UUID? = nil) -> ShiftPlan {
        func task(_ key: String, _ text: String, when: String? = nil, time: String? = nil,
                  note: String? = nil, part: String? = nil, room: String? = nil, employeeID: UUID? = nil) -> ShiftTask {
            ShiftTask(key: key, text: text, note: note, time: time, when: when,
                      part: part ?? when ?? "shift", groupTitle: room, employeeID: employeeID)
        }
        var assigned = [
            task("demo-o1", "Unlock the front door and turn on the lights", when: "opening", time: "08:30"),
            task("demo-o2", "Start the check-in iPad and the speakers", when: "opening"),
            task("demo-o3", "Fill the water station", when: "opening"),
            task("demo-s1", "Greet members and check them in for each class"),
            task("demo-s2", "Wipe down mats and props between classes", part: "cleaning", room: "Studio A"),
            task("demo-s3", "Restock towels in both studios", time: "13:00"),
            task("demo-s4", "Walk the floor between classes: check the bathrooms for paper and soap, empty the small bins, and make sure the hallway is clear for the next group coming up the stairs"),
            task("demo-s5", "Answer messages in the front desk inbox", note: "Flag anything about refunds for the studio chair"),
            task("demo-c1", "Run the laundry and fold the clean towels", when: "closing"),
            task("demo-c2", "Turn off the speakers and lights, then lock the front door", when: "closing"),
            task("demo-p1", "Count the cash box and log it in the binder", employeeID: coordinatorID),
        ]
        // Plausible times earlier today: never before the studio's midnight
        // and never after `now` (just after midnight they all land on `now`).
        let startOfDay = ShiftTasks.chicagoCalendar.startOfDay(for: now)
        func earlier(minutes: Double) -> Date {
            min(now, max(startOfDay.addingTimeInterval(60), now.addingTimeInterval(-minutes * 60)))
        }
        var day = [
            ShiftTaskDone(key: "demo-o1", name: "Ana R.", at: earlier(minutes: 190)),
            ShiftTaskDone(key: "demo-o2", name: "Luz M.", at: earlier(minutes: 175)),
            ShiftTaskDone(key: "demo-s1", name: "Ana R.", at: earlier(minutes: 60)),
        ]
        var runs: [ShiftTaskRun] = []
        if let openPunchID {
            assigned.append(task("demo-p2", "Check the lost and found box", employeeID: openCoordinatorID))
            let at = earlier(minutes: 45)
            day.append(ShiftTaskDone(key: "demo-p2", name: "Frida O.", at: at))
            runs.append(ShiftTaskRun(punchID: openPunchID, parts: [], ticked: ["demo-p2"], submittedAt: nil,
                                     ticks: ["demo-p2": at], kioskTicked: ["demo-p2"]))
        }
        return ShiftPlan(today: ShiftTasks.chicagoDay(now), assigned: assigned, day: day, runs: runs, fetchedAt: now)
    }
}
#endif
