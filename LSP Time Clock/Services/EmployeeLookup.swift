import Foundation
import SwiftData

/// Shared employee lookups and validation used by the punch screen,
/// registration, Badge Station, the edit sheet and the CSV importer.
enum EmployeeLookup {
    static func byRFID(_ tag: String, in ctx: ModelContext) -> Employee? {
        var descriptor = FetchDescriptor<Employee>(
            predicate: #Predicate { $0.rfidTag == tag }
        )
        descriptor.fetchLimit = 1
        return (try? ctx.fetch(descriptor))?.first
    }

    static func byID(_ id: UUID, in ctx: ModelContext) -> Employee? {
        var descriptor = FetchDescriptor<Employee>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return (try? ctx.fetch(descriptor))?.first
    }

    /// Case- and whitespace-insensitive email match. Most rows are stored
    /// lowercased, but rows that arrived from the web portal may not be, and
    /// `#Predicate` can't lowercase — so this scans in memory. The roster is
    /// on the order of a hundred people, which makes that trivially cheap.
    static func byEmail(_ email: String, in ctx: ModelContext) -> Employee? {
        let key = normalizedEmail(email)
        guard !key.isEmpty else { return nil }
        let all = (try? ctx.fetch(FetchDescriptor<Employee>())) ?? []
        return all.first { normalizedEmail($0.email) == key }
    }

    static func normalizedEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Deliberately loose: the kiosk only needs to catch obvious typos.
    static func isValidEmail(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("@"), trimmed.contains(".") else { return false }
        return trimmed.count >= 5
    }
}
