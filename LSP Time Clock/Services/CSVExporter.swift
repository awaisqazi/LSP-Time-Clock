import Foundation

enum CSVExporter {
    /// Full-history backup. This is the canonical hand-off file for the web
    /// portal's CSV importer, which is why the punch's own UUID leads the
    /// row: without a stable per-punch key the importer can only append,
    /// and re-importing a corrected backup would duplicate every shift.
    static func csv(from logs: [PunchLog]) -> String {
        let header = "Punch ID,Employee ID,First Name,Last Name,Email,RFID Tag,Profile Role,Shift Role,Scheduled Classes,Actual Classes Taught,Clock In,Clock Out,Hours Logged,Billable Hours,Forced Out\n"
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let sorted = logs.sorted { $0.clockInTime < $1.clockInTime }

        var body = ""
        for log in sorted {
            let punchID = log.id.uuidString
            let id = log.employee?.id.uuidString ?? ""
            let first = log.employee?.firstName ?? ""
            let last = log.employee?.lastName ?? ""
            let email = log.employee?.email ?? ""
            let rfid = log.employee?.rfidTag ?? ""
            let profileRole = log.employee?.profileRole.displayName ?? ""
            let shiftRoleName = log.shiftRole.displayName
            let scheduled = "\(log.scheduledClasses)"
            let actual = "\(log.actualClassesTaught)"
            let inStr = iso.string(from: log.clockInTime)
            let outStr = log.clockOutTime.map { iso.string(from: $0) } ?? ""
            let hoursLogged = log.totalHours.map { String(format: "%.2f", $0) } ?? ""
            let billable = formattedBillableHours(for: log)
            let forced = log.wasForcedOut ? "true" : "false"

            body += [
                punchID,
                id,
                escape(first),
                escape(last),
                escape(email),
                escape(rfid),
                escape(profileRole),
                escape(shiftRoleName),
                scheduled,
                actual,
                inStr,
                outStr,
                hoursLogged,
                billable,
                forced
            ].joined(separator: ",") + "\n"
        }
        return header + body
    }

    /// Format `PunchLog.billableHours` for export. Open shifts emit a blank
    /// cell — payroll never pays an in-flight shift, and showing "0.00" for
    /// an instructor still on the floor would understate the row.
    private static func formattedBillableHours(for log: PunchLog) -> String {
        guard log.clockOutTime != nil else { return "" }
        guard let value = log.billableHours else { return "" }
        return String(format: "%.2f", value)
    }

    /// UTF-8 byte-order mark. Excel (Mac and Windows) only reads a CSV as
    /// UTF-8 when it starts with one; without it, accented names such as
    /// Martínez or Saldaña open as mojibake.
    ///
    /// Safe for every reader of these files: the web portal's importer
    /// (`parseCsv`, `parseKioskCsv` and `normalizeHeader` in
    /// src/lib/dashboard/timeclock.js) strips a leading U+FEFF before the
    /// header row is matched, `File.text()` drops it while decoding, and the
    /// kiosk's own bulk importer (`parseImport`) strips it too.
    static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    static func writeToTempFile(_ csv: String, fileName: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        var data = utf8BOM
        data.append(Data(csv.utf8))
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Roster Export

    /// Roster CSV with the columns admins use for HRIS imports / payroll
    /// onboarding: name, RFID card #, PIN, role, status. Pending-onboarding
    /// employees show a blank RFID column rather than the internal sentinel.
    static func rosterCSV(_ employees: [Employee]) -> String {
        let header = "Full Name,Email,RFID Card,PIN,Role,Classification,Status\n"
        let sorted = employees.sorted { $0.fullName.lowercased() < $1.fullName.lowercased() }
        var body = ""
        for emp in sorted {
            let card = emp.hasAssignedCard ? emp.rfidTag : ""
            let status = emp.isActive ? "Active" : "Inactive"
            body += [
                escape(emp.fullName),
                escape(emp.email),
                escape(card),
                escape(emp.pin),
                escape(emp.role),
                escape(emp.profileRole.displayName),
                status
            ].joined(separator: ",") + "\n"
        }
        return header + body
    }

    // MARK: - Timesheet Export (Date Range)

    /// Timesheet CSV scoped to a date range. Each row is one shift with the
    /// total hours pre-computed in **decimal hours** so a payroll import
    /// can multiply directly by an hourly rate (e.g. `1.50` not `1:30`).
    /// Open shifts (no clock-out) are included with a blank Clock Out and
    /// blank Total Hours so they're visible to whoever is doing payroll.
    static func timesheetCSV(_ logs: [PunchLog], from start: Date, to end: Date) -> String {
        let header = "Date,Employee,Email,Role,Profile Role,Shift Role,Scheduled Classes,Actual Classes Taught,Clock In,Clock Out,Hours Logged,Billable Hours,Forced Out\n"
        let dateOnly = DateFormatter()
        dateOnly.dateFormat = "yyyy-MM-dd"
        let dateTime = DateFormatter()
        dateTime.dateFormat = "yyyy-MM-dd HH:mm"

        let inRange = logs
            .filter { $0.clockInTime >= start && $0.clockInTime <= end }
            .sorted { $0.clockInTime < $1.clockInTime }

        var body = ""
        for log in inRange {
            let name = log.employee?.fullName ?? "—"
            let email = log.employee?.email ?? ""
            let role = log.employee?.role ?? ""
            let profileRole = log.employee?.profileRole.displayName ?? ""
            let shiftRoleName = log.shiftRole.displayName
            let scheduled = "\(log.scheduledClasses)"
            let actual = "\(log.actualClassesTaught)"
            let hoursLogged = log.totalHours.map { String(format: "%.2f", $0) } ?? ""
            let billable = formattedBillableHours(for: log)
            let outStr = log.clockOutTime.map(dateTime.string(from:)) ?? ""
            let forced = log.wasForcedOut ? "true" : "false"
            body += [
                dateOnly.string(from: log.clockInTime),
                escape(name),
                escape(email),
                escape(role),
                escape(profileRole),
                escape(shiftRoleName),
                scheduled,
                actual,
                dateTime.string(from: log.clockInTime),
                outStr,
                hoursLogged,
                billable,
                forced
            ].joined(separator: ",") + "\n"
        }
        return header + body
    }

    // MARK: - Bulk Import Template

    /// Blank template the admin can fill in and re-upload to bulk-create
    /// pending employees. A single example row is included so it's obvious
    /// what shape the file should be in.
    static func bulkImportTemplate() -> String {
        """
        First Name,Last Name,Email,Classification,RFID Card
        Jane,Doe,jane@example.com,Instructor,
        """
    }

    // MARK: - Bulk Import Parser

    struct ImportRow: Equatable {
        var firstName: String
        var lastName: String
        var email: String
        /// Optional columns — `nil` when the column is absent or the cell
        /// is blank/unrecognized, in which case the importer's defaults
        /// (Instructor / Active / pending badge) apply.
        var classification: EmployeeRole? = nil
        var isActive: Bool? = nil
        /// Already normalized with `RFIDTag.normalize`; never a placeholder.
        var rfidTag: String? = nil
    }

    enum ImportError: LocalizedError {
        case empty
        case missingHeader(found: [String])

        var errorDescription: String? {
            switch self {
            case .empty:
                return "The CSV file is empty."
            case .missingHeader(let found):
                let foundList = found.isEmpty ? "no headers" : found.joined(separator: ", ")
                return "Missing required headers. Need an Email column plus either First Name + Last Name or a single Name. Found: \(foundList)."
            }
        }
    }

    /// Parses an uploaded CSV. Recognized headers (case-insensitive):
    /// `First Name` + `Last Name` + `Email`, or a combined `Name` /
    /// `Full Name` + `Email`. Optional: `Classification` (Instructor /
    /// Coordinator / Both), `Status` (Active / Inactive) and `RFID Card` /
    /// `RFID Tag` / `RFID`. The app's own roster export imports cleanly.
    /// Strips a UTF-8 BOM if Numbers/Excel injected one. Rows with a blank
    /// email are skipped.
    static func parseImport(_ text: String) throws -> [ImportRow] {
        var working = text
        // Excel and Numbers happily prepend a UTF-8 BOM that wrecks an
        // otherwise-valid header match. Strip it before parsing anything.
        if working.first == "\u{FEFF}" {
            working.removeFirst()
        }

        let lines = splitRows(working)
        guard !lines.isEmpty else { throw ImportError.empty }

        let header = parseRow(lines[0]).map(normalizeHeader)
        guard let emailIdx = header.firstIndex(of: "email") else {
            throw ImportError.missingHeader(found: header)
        }

        let firstIdx = header.firstIndex(of: "first name")
            ?? header.firstIndex(of: "firstname")
            ?? header.firstIndex(of: "first")
        let lastIdx = header.firstIndex(of: "last name")
            ?? header.firstIndex(of: "lastname")
            ?? header.firstIndex(of: "last")
        let combinedNameIdx = header.firstIndex(of: "name")
            ?? header.firstIndex(of: "full name")
            ?? header.firstIndex(of: "fullname")

        let classificationIdx = header.firstIndex(of: "classification")
            ?? header.firstIndex(of: "profile role")
        let statusIdx = header.firstIndex(of: "status")
        let rfidIdx = header.firstIndex(of: "rfid card")
            ?? header.firstIndex(of: "rfid tag")
            ?? header.firstIndex(of: "rfid")

        // Need at least one source for the name (combined or split).
        guard firstIdx != nil || lastIdx != nil || combinedNameIdx != nil else {
            throw ImportError.missingHeader(found: header)
        }

        var rows: [ImportRow] = []
        for raw in lines.dropFirst() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let cells = parseRow(raw)

            let email = cell(cells, at: emailIdx)
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard !email.isEmpty else { continue }

            let firstFromSplit = firstIdx.map { cell(cells, at: $0).trimmingCharacters(in: .whitespaces) } ?? ""
            let lastFromSplit = lastIdx.map { cell(cells, at: $0).trimmingCharacters(in: .whitespaces) } ?? ""

            let first: String
            let last: String
            if !firstFromSplit.isEmpty || !lastFromSplit.isEmpty {
                first = firstFromSplit
                last = lastFromSplit
            } else if let combinedIdx = combinedNameIdx {
                let combined = cell(cells, at: combinedIdx).trimmingCharacters(in: .whitespaces)
                (first, last) = splitName(combined)
            } else {
                first = ""
                last = ""
            }

            var row = ImportRow(firstName: first, lastName: last, email: email)
            if let idx = classificationIdx {
                row.classification = parseClassification(cell(cells, at: idx))
            }
            if let idx = statusIdx {
                row.isActive = parseStatus(cell(cells, at: idx))
            }
            if let idx = rfidIdx {
                row.rfidTag = parseTag(cell(cells, at: idx))
            }
            rows.append(row)
        }
        return rows
    }

    private static func parseClassification(_ value: String) -> EmployeeRole? {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return EmployeeRole.allCases.first { $0.rawValue == key || $0.displayName.lowercased() == key }
    }

    private static func parseStatus(_ value: String) -> Bool? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "active": true
        case "inactive": false
        default: nil
        }
    }

    private static func parseTag(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // A placeholder that leaked into a spreadsheet is "no badge", not a
        // badge called "PENDINGxxxx" (normalize would strip the colon).
        guard !RFIDTag.isPlaceholder(trimmed) else { return nil }
        let tag = RFIDTag.normalize(trimmed)
        return tag.isEmpty ? nil : tag
    }

    private nonisolated static func normalizeHeader(_ value: String) -> String {
        let stripped = value
            .replacingOccurrences(of: "\u{FEFF}", with: "")   // BOM
            .replacingOccurrences(of: "\u{00A0}", with: " ")  // non-breaking space
            .replacingOccurrences(of: "_", with: " ")          // first_name → first name
        // Collapse any run of whitespace/newlines into a single regular space
        // so "First   Name", "First\u{00A0}Name", "First\tName", and trailing
        // CR/LF artifacts all normalize identically.
        let collapsed = stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.lowercased()
    }

    private nonisolated static func cell(_ cells: [String], at index: Int) -> String {
        cells.indices.contains(index) ? cells[index] : ""
    }

    private static func splitName(_ value: String) -> (String, String) {
        let parts = value.split(
            separator: " ",
            maxSplits: 1,
            omittingEmptySubsequences: true
        )
        let first = parts.first.map(String.init) ?? ""
        let last = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        return (first, last)
    }

    /// Split CSV text into row strings while honoring quoted newlines.
    ///
    /// Critical detail: Swift iterates strings by extended grapheme cluster,
    /// and `"\r\n"` is *one* Character — equal to neither `"\r"` nor `"\n"`.
    /// That means equality checks against either character silently drop the
    /// CRLF that Numbers/Excel actually emit, collapsing the whole file into
    /// one row. `Character.isNewline` matches the combined CRLF grapheme as
    /// well as LF, CR, VT, FF, NEL, LS, and PS, so this is the only reliable
    /// way to find row boundaries.
    private nonisolated static func splitRows(_ text: String) -> [String] {
        var rows: [String] = []
        var current = ""
        var inQuotes = false

        for ch in text {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes && ch.isNewline {
                if !current.isEmpty { rows.append(current) }
                current = ""
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }

    /// Parse a single CSV row into cells, handling quoted commas and
    /// escaped double quotes (`""` → `"`).
    private static func parseRow(_ row: String) -> [String] {
        var cells: [String] = []
        var current = ""
        var inQuotes = false
        var i = row.startIndex

        while i < row.endIndex {
            let ch = row[i]
            if ch == "\"" {
                if inQuotes {
                    let next = row.index(after: i)
                    if next < row.endIndex, row[next] == "\"" {
                        current.append("\"")
                        i = next
                    } else {
                        inQuotes = false
                    }
                } else {
                    inQuotes = true
                }
            } else if ch == "," && !inQuotes {
                cells.append(current)
                current = ""
            } else {
                current.append(ch)
            }
            i = row.index(after: i)
        }
        cells.append(current)
        return cells
    }

    private static func escape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }
}
