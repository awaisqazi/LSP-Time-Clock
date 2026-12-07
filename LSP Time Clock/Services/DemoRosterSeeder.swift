#if DEBUG
import Foundation
import SwiftData

/// Debug-only fixture roster for exercising Badge Station and the punch
/// flow in the simulator. Triggered by launching with `-seedDemoRoster`:
///
///     xcrun simctl launch <udid> com.fez.LSP-Time-Clock -seedDemoRoster
///
/// Every name is fictional and every email is @example.com. Seeding only
/// happens into an *empty* store and never when cloud sync is configured,
/// so fake people can't be pushed to the studio's real Supabase project.
/// The whole file is compiled out of Release builds.
enum DemoRosterSeeder {
    static let launchArgument = "-seedDemoRoster"
    /// Debug-only: open the admin PIN pad at launch (the PIN is still
    /// required). Exists because simulator automation can't triple-tap.
    static let openAdminPINArgument = "-openAdminPIN"

    static func seedIfRequested(in context: ModelContext) {
        guard ProcessInfo.processInfo.arguments.contains(launchArgument) else { return }
        guard !SupabaseConfig.isConfigured else {
            print("[DemoRosterSeeder] Skipped: cloud sync is configured on this device.")
            return
        }
        seed(in: context)
    }

    /// `-shiftTasksDemo` only: the store there is in memory and the sync
    /// engine inert, so seeding does not depend on the cloud setting.
    static func seedForShiftTasksDemo(in context: ModelContext) {
        guard ShiftTasksDemo.isActive else { return }
        seed(in: context)
    }

    private static func seed(in context: ModelContext) {
        let existing = (try? context.fetchCount(FetchDescriptor<Employee>())) ?? 0
        guard existing == 0 else {
            print("[DemoRosterSeeder] Skipped: store already has \(existing) employees.")
            return
        }

        // (first, last, tag, role, active)
        let badged: [(String, String, String, EmployeeRole, Bool)] = [
            ("Avery", "Quinlan", "0019990001", .instructor, true),
            ("Bea", "Castellano", "0010741377", .coordinator, true),
            ("Carmen", "Ibarra", "0010742019", .both, true),
            ("Dalia", "Fuentes", "0010742266", .instructor, true),
            ("Elena", "Marquez", "0010743150", .instructor, true),
            ("Frida", "Ortega", "0010743411", .coordinator, true),
            ("Gabi", "Romero", "0010744002", .instructor, true),
            ("Hana", "Silva", "0010744587", .both, true),
            ("Isa", "Torres", "0010745120", .instructor, true),
            ("Juno", "Vega", "0010745333", .instructor, true),
            ("Kat", "Navarro", "0010746001", .instructor, true),
            // Deactivated but still holding a badge: the public kiosk must
            // refuse it, and Badge Station must treat it as owned.
            ("Lola", "Benitez", "0010746789", .instructor, false),
        ]

        let pending: [(String, String, EmployeeRole, Bool)] = [
            ("Marisol", "Valdivia-Montenegro", .instructor, true),
            ("Ximena", "de la Fuente Aguirre", .instructor, true),
            ("Maribel", "Acosta", .coordinator, true),
            ("Nadia", "Bustamante", .instructor, true),
            ("Olivia", "Cardenas", .both, true),
            ("Paz", "Delgado", .instructor, true),
            ("Quetzalli", "Esparza-Villanueva de la Cruz", .instructor, true),
            ("Rosa", "Figueroa", .instructor, true),
            ("Sofia", "Guerrero", .instructor, true),
            ("Tamsin", "Herrera", .instructor, false), // inactive + pending
        ]

        for (first, last, tag, role, active) in badged {
            let e = Employee(
                rfidTag: tag,
                firstName: first,
                lastName: last,
                email: email(first, last),
                photoFileName: "",
                isActive: active,
                profileRole: role
            )
            context.insert(e)
        }
        for (first, last, role, active) in pending {
            let e = Employee(
                rfidTag: Employee.makePendingTag(),
                firstName: first,
                lastName: last,
                email: email(first, last),
                photoFileName: "",
                isActive: active,
                profileRole: role
            )
            context.insert(e)
        }

        do {
            try context.save()
            print("[DemoRosterSeeder] Seeded \(badged.count + pending.count) demo employees.")
        } catch {
            print("[DemoRosterSeeder] Save failed: \(error)")
        }
    }

    private static func email(_ first: String, _ last: String) -> String {
        let slug = "\(first).\(last)"
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
        return "\(slug)@example.com"
    }
}
#endif
