#if DEBUG
import Foundation
import SwiftData

// MARK: - Fake PostgREST / GoTrue server
//
// Scripted, in-process stand-in for the Supabase project. It implements just
// enough of PostgREST to exercise the sync engine faithfully: the keyset
// `or=(…)` filter, `gte.` lower bounds, `in.(…)`, ordering by
// (updated_at, id) at microsecond precision, a hard response cap, upsert
// with merge-duplicates stamping `updated_at`, PATCH, transactional batch
// rejection, 401 on a bad bearer, scripted 429/5xx, and a transport outage.
// Nothing here touches the network.

nonisolated final class FakeSupabaseServer: SyncTransport, @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let table: String
        let query: [String: String]
        let status: Int
        let rows: Int
    }

    private let lock = NSLock()
    private var tables: [String: [UUID: [String: Any]]] = [:]
    private var hidden: Set<UUID> = []
    private var clock: Int64
    private var rejections: [UUID: (Int, String)] = [:]
    private var failingPosts: [String: Int] = [:]
    private var failingPatches: [String: Int] = [:]
    private var offlineAfter: (table: String, remaining: Int)?
    private var scripted: [(method: String, table: String, status: Int, retryAfter: String?)] = []
    private var issuedAccess: Set<String> = []
    private var validRefresh: Set<String> = []
    private var tokenCounter = 0
    private var _requests: [Request] = []
    private var _posts: [(table: String, rows: [[String: Any]])] = []
    private var _grants: [String] = []
    private var _heartbeats: [[String: Any]] = []
    private var _cap = 1000
    private var _offline = false

    let email = "kiosk@selftest.invalid"
    let password = "correct-horse"

    init(startingAt start: Date = Date().addingTimeInterval(-7200)) {
        clock = Int64(start.timeIntervalSince1970) * 1_000_000
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Script controls

    var cap: Int {
        get { locked { _cap } }
        set { locked { _cap = newValue } }
    }
    var offline: Bool {
        get { locked { _offline } }
        set { locked { _offline = newValue } }
    }
    var requests: [Request] { locked { _requests } }
    var posts: [(table: String, rows: [[String: Any]])] { locked { _posts } }
    var grants: [String] { locked { _grants } }
    var heartbeats: [[String: Any]] { locked { _heartbeats } }
    var now: Int64 { locked { clock } }

    func resetLog() { locked { _requests = []; _posts = []; _grants = []; _heartbeats = [] } }
    func reject(_ id: UUID, status: Int, body: String) { locked { rejections[id] = (status, body) } }
    func accept(_ id: UUID) { locked { _ = rejections.removeValue(forKey: id) } }
    func failPosts(to table: String, status: Int?) { locked { failingPosts[table] = status } }
    func failPatches(to table: String, status: Int?) { locked { failingPatches[table] = status } }
    /// Simulates the network dropping mid-pull: after `count` more GETs on
    /// `table` succeed, every request fails at the transport level.
    func goOffline(afterGets count: Int, on table: String) { locked { offlineAfter = (table, count) } }
    func script(_ method: String, _ table: String, status: Int, retryAfter: String? = nil) {
        locked { scripted.append((method, table, status, retryAfter)) }
    }
    func hide(_ id: UUID) { locked { _ = hidden.insert(id) } }
    func unhide(_ id: UUID) { locked { _ = hidden.remove(id) } }
    func advanceClock(seconds: Double) { locked { clock += Int64(seconds * 1_000_000) } }
    func issueSession() -> (access: String, refresh: String) { locked { issueTokens() } }

    func rows(_ table: String) -> [UUID: [String: Any]] { locked { tables[table] ?? [:] } }

    /// Highest (updated_at, id) currently visible in a table.
    func maxKey(_ table: String) -> (raw: String, id: UUID)? {
        locked {
            let visible = (tables[table] ?? [:]).filter { !hidden.contains($0.key) }
            return visible.values
                .map { (raw: $0["updated_at"] as! String, id: UUID(uuidString: $0["id"] as! String)!) }
                .max { Self.less($0.raw, $0.id, $1.raw, $1.id) }
        }
    }

    // MARK: Seeding

    @discardableResult
    func seedEmployee(id: UUID = UUID(), tag: String, first: String, last: String = "Test", at micros: Int64? = nil) -> UUID {
        locked {
            let stamp = Self.format(micros ?? tick())
            tables[SupabaseTable.employees, default: [:]][id] = [
                "id": id.uuidString.lowercased(), "rfid_tag": tag, "first_name": first, "last_name": last,
                "email": "\(first.lowercased())@example.invalid", "pin": "1234", "job_title": "Instructor",
                "profile_role": "instructor", "is_active": true, "created_at": stamp, "updated_at": stamp,
                "deleted_at": NSNull(),
            ]
        }
        return id
    }

    @discardableResult
    func seedPunch(id: UUID = UUID(), employee: UUID, clockIn: Date, open: Bool = false, at micros: Int64? = nil) -> UUID {
        locked {
            let stamp = Self.format(micros ?? tick())
            tables[SupabaseTable.punches, default: [:]][id] = [
                "id": id.uuidString.lowercased(), "employee_id": employee.uuidString.lowercased(),
                "clock_in_at": SupabaseDate.string(from: clockIn),
                "clock_out_at": open ? NSNull() : SupabaseDate.string(from: clockIn.addingTimeInterval(5400)),
                "was_forced_out": false, "shift_role": "instructor", "scheduled_classes": 1,
                "actual_classes_taught": 1, "source": "portal", "note": "", "created_at": stamp,
                "updated_at": stamp, "deleted_at": NSNull(),
            ]
        }
        return id
    }

    /// Portal-side edit: sets a column and re-stamps the row like the
    /// BEFORE UPDATE trigger does.
    func edit(_ table: String, _ id: UUID, _ column: String, _ value: Any) {
        locked {
            tables[table]?[id]?[column] = value
            tables[table]?[id]?["updated_at"] = Self.format(tick())
        }
    }

    func restamp(_ table: String, _ id: UUID) {
        locked { tables[table]?[id]?["updated_at"] = Self.format(tick()) }
    }

    // MARK: Transport

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try locked { try handle(request) }
    }

    private func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        if _offline { throw URLError(.notConnectedToInternet) }
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return respond(url: nil, 400, "bad url")
        }
        let method = request.httpMethod ?? "GET"
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }

        // Real PostgREST decodes a literal `+` as a space.
        if components.percentEncodedQuery?.contains("+") == true {
            return respond(url: url, 400, #"{"message":"literal + in query string"}"#)
        }

        if url.path.hasSuffix("/auth/v1/token") {
            return token(url: url, grant: query["grant_type"] ?? "", body: request.httpBody)
        }
        guard url.path.contains("/rest/v1/"), let table = url.path.split(separator: "/").last.map(String.init) else {
            return respond(url: url, 404, "{}")
        }

        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        guard auth.hasPrefix("Bearer "), issuedAccess.contains(String(auth.dropFirst(7))) else {
            log(method, table, query, 401, 0)
            return respond(url: url, 401, #"{"message":"JWT expired"}"#)
        }

        if let i = scripted.firstIndex(where: { $0.method == method && $0.table == table }) {
            let entry = scripted.remove(at: i)
            log(method, table, query, entry.status, 0)
            return respond(url: url, entry.status, #"{"message":"scripted"}"#, retryAfter: entry.retryAfter)
        }

        switch method {
        case "GET":
            if let trip = offlineAfter, trip.table == table {
                if trip.remaining <= 0 {
                    _offline = true
                    offlineAfter = nil
                    throw URLError(.notConnectedToInternet)
                }
                offlineAfter = (table, trip.remaining - 1)
            }
            return get(url: url, table: table, query: query)
        case "POST": return post(url: url, table: table, query: query, body: request.httpBody)
        case "PATCH": return patch(url: url, table: table, query: query, body: request.httpBody)
        default: return respond(url: url, 405, "{}")
        }
    }

    private func get(url: URL, table: String, query: [String: String]) -> (Data, HTTPURLResponse) {
        // Decorated once per request: (µs, lowercase id, row).
        var rows: [(m: Int64, id: String, row: [String: Any])] = (tables[table] ?? [:])
            .filter { !hidden.contains($0.key) }
            .map { (Self.micros($0.value["updated_at"] as? String ?? "") ?? 0, $0.value["id"] as! String, $0.value) }

        if let v = query["updated_at"] {
            guard v.hasPrefix("gte."), let bound = Self.micros(String(v.dropFirst(4))) else {
                return respond(url: url, 400, #"{"message":"bad updated_at filter"}"#)
            }
            rows = rows.filter { $0.m >= bound }
        }
        if let v = query["or"] {
            guard let (raw, id) = Self.parseKeyset(v), let bound = Self.micros(raw) else {
                return respond(url: url, 400, #"{"message":"bad or filter"}"#)
            }
            let boundID = id.uuidString.lowercased()
            rows = rows.filter { $0.m > bound || ($0.m == bound && $0.id > boundID) }
        }
        if let v = query["id"] {
            guard v.hasPrefix("in.(") else { return respond(url: url, 400, "{}") }
            let ids = Set(v.dropFirst(4).dropLast().split(separator: ",").map(String.init))
            rows = rows.filter { ids.contains($0.id) }
        }
        if query["is_active"] == "eq.true" {
            rows = rows.filter { ($0.row["is_active"] as? Bool) ?? true }
        }
        if table == SupabaseTable.employees || table == SupabaseTable.punches, query["id"] == nil {
            guard query["order"] == "updated_at.asc,id.asc" else {
                return respond(url: url, 400, #"{"message":"unexpected order"}"#)
            }
        }
        rows.sort { $0.m != $1.m ? $0.m < $1.m : $0.id < $1.id }
        let limit = min(Int(query["limit"] ?? "") ?? _cap, _cap)
        let page = rows.prefix(limit).map(\.row)
        log("GET", table, query, 200, page.count)
        let data = (try? JSONSerialization.data(withJSONObject: page)) ?? Data("[]".utf8)
        return respond(url: url, 200, data)
    }

    private func post(url: URL, table: String, query: [String: String], body: Data?) -> (Data, HTTPURLResponse) {
        guard let body, let rows = (try? JSONSerialization.jsonObject(with: body)) as? [[String: Any]] else {
            return respond(url: url, 400, "{}")
        }
        if table == SupabaseTable.kioskStatus {
            _heartbeats.append(contentsOf: rows)
            log("POST", table, query, 201, rows.count)
            return respond(url: url, 201, Data())
        }
        if let status = failingPosts[table] {
            log("POST", table, query, status, rows.count)
            return respond(url: url, status, #"{"message":"service unavailable"}"#)
        }
        // A batch is one statement: any bad row fails the whole request.
        for row in rows {
            if let id = (row["id"] as? String).flatMap(UUID.init(uuidString:)), let rejection = rejections[id] {
                log("POST", table, query, rejection.0, rows.count)
                return respond(url: url, rejection.0, rejection.1)
            }
            // FK: punches.employee_id → employees.id
            if table == SupabaseTable.punches {
                let employeeID = (row["employee_id"] as? String).flatMap(UUID.init(uuidString:))
                if employeeID.flatMap({ tables[SupabaseTable.employees]?[$0] }) == nil {
                    log("POST", table, query, 409, rows.count)
                    return respond(url: url, 409, #"{"code":"23503","message":"insert or update on table \"timeclock_punches\" violates foreign key constraint"}"#)
                }
            }
        }
        for row in rows {
            guard let id = (row["id"] as? String).flatMap(UUID.init(uuidString:)) else { continue }
            var merged = tables[table]?[id] ?? ["deleted_at": NSNull()]
            for (key, value) in row { merged[key] = value }
            merged["id"] = id.uuidString.lowercased()
            merged["updated_at"] = Self.format(tick())
            tables[table, default: [:]][id] = merged
        }
        _posts.append((table, rows))
        log("POST", table, query, 201, rows.count)
        return respond(url: url, 201, Data())
    }

    private func patch(url: URL, table: String, query: [String: String], body: Data?) -> (Data, HTTPURLResponse) {
        guard let filter = query["id"], filter.hasPrefix("eq."), let id = UUID(uuidString: String(filter.dropFirst(3))),
              let body, let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return respond(url: url, 400, "{}")
        }
        if let status = failingPatches[table] {
            log("PATCH", table, query, status, 1)
            return respond(url: url, status, #"{"message":"service unavailable"}"#)
        }
        if tables[table]?[id] != nil {
            for (key, value) in payload { tables[table]?[id]?[key] = value }
            tables[table]?[id]?["updated_at"] = Self.format(tick())
        }
        log("PATCH", table, query, 204, 1)
        return respond(url: url, 204, Data())
    }

    private func token(url: URL, grant: String, body: Data?) -> (Data, HTTPURLResponse) {
        _grants.append(grant)
        let fields = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: String] } ?? [:]
        switch grant {
        case "password":
            guard fields["email"] == email, fields["password"] == password else {
                return respond(url: url, 400, #"{"error":"invalid_grant"}"#)
            }
        case "refresh_token":
            guard let refresh = fields["refresh_token"], validRefresh.remove(refresh) != nil else {
                return respond(url: url, 400, #"{"error":"invalid_grant"}"#)
            }
        default:
            return respond(url: url, 400, "{}")
        }
        let tokens = issueTokens()
        let json = #"{"access_token":"\#(tokens.access)","refresh_token":"\#(tokens.refresh)","expires_in":3600}"#
        return respond(url: url, 200, json)
    }

    private func issueTokens() -> (access: String, refresh: String) {
        tokenCounter += 1
        let access = "access-\(tokenCounter)"
        let refresh = "refresh-\(tokenCounter)"
        issuedAccess.insert(access)
        validRefresh.insert(refresh)
        return (access, refresh)
    }

    // MARK: Helpers

    private func tick() -> Int64 {
        clock += 1_000 // 1 ms per server write
        return clock
    }

    private func log(_ method: String, _ table: String, _ query: [String: String], _ status: Int, _ rows: Int) {
        _requests.append(Request(method: method, table: table, query: query, status: status, rows: rows))
    }

    private func respond(url: URL?, _ status: Int, _ body: String, retryAfter: String? = nil) -> (Data, HTTPURLResponse) {
        respond(url: url, status, Data(body.utf8), retryAfter: retryAfter)
    }

    private func respond(url: URL?, _ status: Int, _ body: Data, retryAfter: String? = nil) -> (Data, HTTPURLResponse) {
        var headers = ["Content-Type": "application/json", "Date": Self.httpDate(clock)]
        if let retryAfter { headers["Retry-After"] = retryAfter }
        let response = HTTPURLResponse(
            url: url ?? URL(string: "https://fake.invalid")!,
            statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        return (body, response)
    }

    static func less(_ a: String, _ aID: UUID, _ b: String, _ bID: UUID) -> Bool {
        let ma = micros(a) ?? 0, mb = micros(b) ?? 0
        if ma != mb { return ma < mb }
        return aID.uuidString.lowercased() < bID.uuidString.lowercased()
    }

    private static let wholeSeconds: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    private static let httpFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    /// Postgres-style `2026-11-14T10:00:00.123456+00:00`.
    static func format(_ micros: Int64) -> String {
        let seconds = micros / 1_000_000
        let fraction = micros % 1_000_000
        let base = wholeSeconds.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        return base + "." + String(format: "%06lld", fraction) + "+00:00"
    }

    static func httpDate(_ micros: Int64) -> String {
        httpFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(micros / 1_000_000)))
    }

    /// Independent parser for the two shapes the fake sees: its own
    /// `…ss.ffffff+00:00` and the engine's `…ss.fffZ` lower bounds.
    static func micros(_ raw: String) -> Int64? {
        guard raw.count >= 19, let whole = wholeSeconds.date(from: String(raw.prefix(19))) else { return nil }
        var digits = ""
        var rest = raw.dropFirst(19)
        if rest.first == "." {
            rest = rest.dropFirst()
            digits = String(rest.prefix(while: \.isNumber))
            rest = rest.dropFirst(digits.count)
        }
        guard rest == "Z" || rest == "+00:00" else { return nil }
        while digits.count < 6 { digits += "0" }
        return Int64(whole.timeIntervalSince1970) * 1_000_000 + (Int64(digits.prefix(6)) ?? 0)
    }

    /// `(updated_at.gt."RAW",and(updated_at.eq."RAW",id.gt.UUID))`
    static func parseKeyset(_ value: String) -> (String, UUID)? {
        let parts = value.components(separatedBy: "\"")
        guard parts.count >= 5, parts[1] == parts[3],
              value.hasPrefix("(updated_at.gt.\""),
              let idRange = value.range(of: "id.gt.") else { return nil }
        let idText = value[idRange.upperBound...].prefix(while: { $0 != ")" })
        guard let id = UUID(uuidString: String(idText)) else { return nil }
        return (parts[1], id)
    }
}

// MARK: - Self-test runner

@MainActor
enum SyncSelfTest {

    struct Failure: Error { let why: String }
    /// Thrown when a scenario cannot run in this environment. Reported as
    /// SKIP, never counted as a pass.
    struct Skip: Error { let why: String }

    static func expect(_ condition: Bool, _ why: @autoclosure () throws -> String) throws {
        if !condition { throw Failure(why: (try? why()) ?? "(message unavailable)") }
    }

    static func makeInMemoryContainer() -> ModelContainer {
        let schema = Schema([Employee.self, PunchLog.self, PendingDeletion.self, KioskMessage.self, MessageReceipt.self, ShiftSignoff.self])
        // swiftlint:disable:next force_try
        return try! ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    /// Engine for the App while the self-test runs: unconfigured, fake
    /// transport that is permanently offline, throwaway settings.
    static func makeInertEngine(container: ModelContainer) -> SyncEngine {
        let server = FakeSupabaseServer()
        server.offline = true
        let suite = "lsp.selftest.inert"
        UserDefaults().removePersistentDomain(forName: suite)
        let credentials = CredentialStore(keychain: nil, defaultsSuite: suite)
        let defaults = UserDefaults(suiteName: suite)!
        return SyncEngine(container: container, dependencies: SyncDependencies(
            api: SupabaseAPI(transport: server, credentials: credentials, sleeper: { _ in }),
            credentials: credentials,
            state: SyncStateStore(defaults: defaults),
            kioskID: "selftest-inert",
            settings: defaults,
            monitorsConnectivity: false,
            usesBackgroundTasks: false
        ))
    }

    /// One sandboxed world: in-memory store, fake server, throwaway
    /// UserDefaults suite, no Keychain.
    final class Harness {
        let container: ModelContainer
        let server: FakeSupabaseServer
        let credentials: CredentialStore
        let defaults: UserDefaults
        let suite: String
        let sleeps = SleepRecorder()
        private(set) var engine: SyncEngine!

        var context: ModelContext { container.mainContext }

        init(server: FakeSupabaseServer = FakeSupabaseServer(), configure: (CredentialStore, FakeSupabaseServer) -> Void = { creds, server in
            creds.email = server.email
            creds.set(server.password, for: .password)
        }) {
            self.server = server
            container = SyncSelfTest.makeInMemoryContainer()
            suite = "lsp.selftest.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            credentials = CredentialStore(keychain: nil, defaultsSuite: suite)
            configure(credentials, server)
            makeEngine()
        }

        /// (Re)creates engine + API from the persisted sandbox state, as a
        /// relaunch would.
        func makeEngine() {
            let recorder = sleeps
            engine = SyncEngine(container: container, dependencies: SyncDependencies(
                api: SupabaseAPI(transport: server, credentials: credentials, sleeper: { seconds in
                    await recorder.record(seconds)
                }),
                credentials: credentials,
                state: SyncStateStore(defaults: defaults),
                kioskID: "selftest-kiosk",
                settings: defaults,
                monitorsConnectivity: false,
                usesBackgroundTasks: false
            ))
        }

        func count<T: PersistentModel>(_ type: T.Type) throws -> Int {
            try context.fetchCount(FetchDescriptor<T>())
        }

        func cleanup() {
            UserDefaults().removePersistentDomain(forName: suite)
        }
    }

    actor SleepRecorder {
        private(set) var delays: [TimeInterval] = []
        func record(_ seconds: TimeInterval) { delays.append(seconds) }
    }

    /// Counts real saves on a context (any save is a model write: the
    /// engine only saves when `hasChanges`).
    final class SaveCounter {
        private(set) var saves = 0
        private var token: NSObjectProtocol?
        init(_ context: ModelContext) {
            token = NotificationCenter.default.addObserver(
                forName: ModelContext.didSave, object: context, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.saves += 1 }
            }
        }
        func stop() { if let token { NotificationCenter.default.removeObserver(token) } }
    }

    /// Measures how long the main actor goes without running other work.
    final class Ticker {
        private(set) var ticks = 0
        private(set) var maxGap: TimeInterval = 0
        private var task: Task<Void, Never>?
        func start() {
            task = Task { [weak self] in
                var last = Date()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(4))
                    let now = Date()
                    self?.ticks += 1
                    self?.maxGap = max(self?.maxGap ?? 0, now.timeIntervalSince(last))
                    last = now
                }
            }
        }
        func stop() { task?.cancel() }
    }

    // MARK: Runner

    private static var passed = 0
    private static var failed = 0
    private static var skipped = 0

    private static func emit(_ line: String) {
        print(line)
        fflush(stdout)
    }

    private static func run(_ name: String, _ body: () async throws -> String?) async {
        do {
            let note = try await body()
            passed += 1
            emit("SELFTEST PASS \(name)" + (note.map { " (\($0))" } ?? ""))
        } catch let skip as Skip {
            skipped += 1
            emit("SELFTEST SKIP \(name): \(skip.why)")
        } catch let failure as Failure {
            failed += 1
            emit("SELFTEST FAIL \(name): \(failure.why)")
        } catch {
            failed += 1
            emit("SELFTEST FAIL \(name): threw \(error)")
        }
    }

    static func runAll() async -> (passed: Int, failed: Int) {
        passed = 0
        failed = 0
        skipped = 0
        emit("SELFTEST START")
        await run("a-first-pull-2500-punches-500-row-pages-1000-row-server-cap", firstPull)
        await run("a2-server-cap-below-page-size", serverCapBelowPage)
        await run("b-identical-updated-at", identicalTimestamps)
        await run("b2-late-commit-inside-overlap", lateCommit)
        await run("c-unchanged-repull-no-writes", unchangedRepull)
        await run("d-punch-before-employee", punchBeforeEmployee)
        await run("e-bad-row-quarantined", quarantine)
        await run("e2-stage-failure-still-pulls-and-heartbeats", stageFailure)
        await run("e3-many-scattered-bad-rows-make-progress", scatteredBadRows)
        await run("e4-punches-wait-for-rejected-employee", punchesWaitForEmployee)
        await run("f-rfid-conflict-no-push", rfidConflict)
        await run("g-transport-failure-keeps-session", transportFailure)
        await run("g2-bad-new-password-keeps-session", badNewPassword)
        await run("g3-retry-429-honours-retry-after", retryAfter)
        await run("h-keychain-migration", keychainMigration)
        await run("i-kiosk-identity", kioskIdentity)
        await run("i2-kiosk-identity-ignores-leftover-keychain", kioskIdentityLeftoverKeychain)
        await run("j-partial-pull-clocked-in-flags", partialPullClockedIn)
        await run("k-failed-push-does-not-overwrite-dirty-punch", failedPushKeepsLocal)
        await run("l-pending-deletion-not-resurrected", pendingDeletionNotResurrected)
        await run("m-first-failed-run-not-healthy", firstFailedRunNotHealthy)
        await run("n-shift-tasks-rules", shiftTaskRules)
        await run("n2-shift-tasks-missing-rpc-is-quiet", shiftTasksMissingRPC)
        await run("n3-shift-tasks-overview", shiftTasksOverview)
        await run("n4-shift-tasks-done-today-and-urls", shiftTasksDoneTodayAndURLs)
        await run("n5-shift-tasks-clock-in", shiftTasksClockIn)
        await run("n6-shift-parts-never-both", shiftPartsNeverBoth)
        await run("n7-shift-tasks-demo-plan", shiftTasksDemoPlan)
        await run("n8-shift-tasks-plan-day-matches-punch", shiftTasksPlanDay)
        await run("n9-shift-tasks-card-for-any-part", shiftTasksAnyPart)
        await run("n10-shift-signoff-params", shiftSignoffParams)
        await run("n11-shift-tasks-tick-times", shiftTasksTickTimes)
        await run("n12-shift-tasks-as-of", shiftTasksAsOf)
        await run("n13-shift-draft-accumulates", shiftDraftAccumulates)
        await run("n14-shift-draft-folds-into-final", shiftDraftFolds)
        await run("n15-shift-local-ticks-overlay", shiftLocalOverlay)
        await run("n16-shift-draft-params", shiftDraftParams)
        await run("n17-shift-draft-not-pushed-while-off", shiftDraftNotPushed)
        emit("SELFTEST DONE passed=\(passed) failed=\(failed) skipped=\(skipped)")
        return (passed, failed)
    }

    // MARK: Scenario helpers

    private static func base(_ server: FakeSupabaseServer) -> Int64 { server.now }

    private static func expectWatermark(_ h: Harness, _ table: String) throws {
        guard let expected = h.server.maxKey(table) else { throw Failure(why: "\(table): server empty") }
        let actual = h.engine.persisted.watermarks[table]
        try expect(actual?.raw == expected.raw && actual?.id == expected.id,
                   "\(table) watermark \(actual?.raw ?? "nil")/\(actual?.id.uuidString.prefix(8) ?? "nil") != server max \(expected.raw)/\(expected.id.uuidString.prefix(8))")
    }

    private static func gets(_ h: Harness, _ table: String) -> [FakeSupabaseServer.Request] {
        h.server.requests.filter { $0.method == "GET" && $0.table == table }
    }

    // MARK: (a) first pull of 2,500 punches + 80 employees, 1000-row cap

    static func firstPull() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server)
        var employees: [UUID] = []
        for i in 0..<80 {
            employees.append(h.server.seedEmployee(tag: "CARD-\(i)", first: "Emp\(i)", at: start + Int64(i) * 10_000))
        }
        for i in 0..<2500 {
            // Groups of five share an updated_at (ties exercise the id tiebreak).
            h.server.seedPunch(employee: employees[i % 80], clockIn: Date().addingTimeInterval(Double(-i) * 3600),
                               at: start + 1_000_000 + Int64(i / 5) * 1_000)
        }
        h.server.advanceClock(seconds: 5)
        h.server.cap = 1000

        let ticker = Ticker()
        ticker.start()
        let began = Date()
        await h.engine.syncNow()
        let elapsed = Date().timeIntervalSince(began)
        ticker.stop()

        try expect(try h.count(Employee.self) == 80, "employees = \(try h.count(Employee.self))")
        try expect(try h.count(PunchLog.self) == 2500, "punches = \(try h.count(PunchLog.self))")
        let orphaned = try h.context.fetchCount(FetchDescriptor<PunchLog>(predicate: #Predicate { $0.employee == nil }))
        try expect(orphaned == 0, "\(orphaned) punches without employee")
        try expectWatermark(h, SupabaseTable.employees)
        try expectWatermark(h, SupabaseTable.punches)
        let punchGets = gets(h, SupabaseTable.punches)
        try expect(punchGets.allSatisfy { $0.rows <= SyncEngine.pageSize && Int($0.query["limit"] ?? "") ?? 9999 <= SyncEngine.pageSize },
                   "a page exceeded \(SyncEngine.pageSize)")
        try expect(h.engine.persisted.skipped.isEmpty, "skipped = \(h.engine.persisted.skipped.count)")
        try expect(h.engine.lastRun?.outcome == .ok, "outcome \(String(describing: h.engine.lastRun?.outcome)) failures \(h.engine.lastRun?.failures ?? [])")
        try expect(!h.server.heartbeats.isEmpty, "no heartbeat")
        try expect(h.engine.persisted.lastSuccessAt != nil, "lastSuccessAt not set")
        try expect(ticker.ticks >= 5, "main actor starved: only \(ticker.ticks) ticks during sync")
        return String(format: "%d punch pages, %.2fs, main-actor ticks %d, max gap %.0f ms",
                      punchGets.count, elapsed, ticker.ticks, ticker.maxGap * 1000)
    }

    // MARK: (a2) server caps responses below our page size

    static func serverCapBelowPage() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server)
        let employee = h.server.seedEmployee(tag: "CARD-A", first: "Ana", at: start)
        for i in 0..<1000 {
            h.server.seedPunch(employee: employee, clockIn: Date().addingTimeInterval(Double(-i) * 600),
                               at: start + 1_000 + Int64(i) * 1_000)
        }
        h.server.cap = 300
        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 1000, "punches = \(try h.count(PunchLog.self)) (silent truncation)")
        try expectWatermark(h, SupabaseTable.punches)
        return "\(gets(h, SupabaseTable.punches).count) punch requests at a 300-row cap"
    }

    // MARK: (b) 1,600 rows sharing one updated_at

    static func identicalTimestamps() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server) + 654_321 // non-millisecond-aligned µs value
        var employees: [UUID] = []
        for i in 0..<10 { employees.append(h.server.seedEmployee(tag: "C\(i)", first: "E\(i)", at: start)) }
        for i in 0..<1600 {
            h.server.seedPunch(employee: employees[i % 10], clockIn: Date().addingTimeInterval(Double(-i) * 900), at: start)
        }
        h.server.advanceClock(seconds: 2)

        await h.engine.syncNow()
        let firstGets = gets(h, SupabaseTable.punches).count
        try expect(try h.count(PunchLog.self) == 1600, "punches = \(try h.count(PunchLog.self))")
        try expect(firstGets <= 6, "first pull used \(firstGets) punch requests (loop?)")
        try expectWatermark(h, SupabaseTable.punches)

        // Second pull inside the overlap window: bounded, no writes.
        h.server.resetLog()
        let saves = SaveCounter(h.context)
        await h.engine.syncNow()
        saves.stop()
        let secondGets = gets(h, SupabaseTable.punches).count
        try expect(secondGets <= 6, "overlap re-pull used \(secondGets) requests")
        try expect(h.engine.lastRun?.modelWrites == 0 && saves.saves == 0,
                   "overlap re-pull wrote \(h.engine.lastRun?.modelWrites ?? -1) rows / \(saves.saves) saves")

        // An hour later: one last overlap read settles the watermark…
        h.server.advanceClock(seconds: 3600)
        h.server.resetLog()
        await h.engine.syncNow()
        let thirdGets = gets(h, SupabaseTable.punches).count
        try expect(thirdGets <= 6 && h.engine.lastRun?.modelWrites == 0, "settling pull: \(thirdGets) requests")
        try expect(h.engine.persisted.watermarks[SupabaseTable.punches]?.settled == true, "watermark did not settle")
        // …after which a pull is a single empty keyset request.
        h.server.resetLog()
        await h.engine.syncNow()
        let fourthGets = gets(h, SupabaseTable.punches)
        try expect(fourthGets.count == 1 && fourthGets[0].rows == 0 && fourthGets[0].query["or"] != nil,
                   "settled pull: \(fourthGets.count) requests, rows \(fourthGets.map(\.rows))")
        return "pull 1: \(firstGets) requests; overlap re-pull: \(secondGets); settling: \(thirdGets); settled: \(fourthGets.count)"
    }

    // MARK: (b2) row stamped before the watermark but committed after the read

    static func lateCommit() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server)
        let employee = h.server.seedEmployee(tag: "LC", first: "Late", at: start)
        for i in 0..<10 {
            h.server.seedPunch(employee: employee, clockIn: Date().addingTimeInterval(Double(-i) * 3600),
                               at: start + 20_000_000 + Int64(i) * 1_000)
        }
        h.server.advanceClock(seconds: 21)
        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 10, "setup")

        // A transaction stamped 15 s *before* the watermark commits only now,
        // and the next sync happens an hour later.
        let late = h.server.seedPunch(employee: employee, clockIn: Date().addingTimeInterval(-50_000), at: start + 5_000_000)
        h.server.advanceClock(seconds: 3600)
        await h.engine.syncNow()
        try expect(EmployeeLookup.byID(employee, in: h.context)?.punchLogs.contains { $0.id == late } == true,
                   "late-committed punch was missed")
        return nil
    }

    // MARK: (c) unchanged re-pull performs no model writes

    static func unchangedRepull() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server)
        var employees: [UUID] = []
        for i in 0..<20 { employees.append(h.server.seedEmployee(tag: "T\(i)", first: "P\(i)", at: start + Int64(i) * 1_000)) }
        for i in 0..<600 {
            h.server.seedPunch(employee: employees[i % 20], clockIn: Date().addingTimeInterval(Double(-i) * 3600),
                               at: start + 100_000 + Int64(i) * 1_000)
        }
        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 600, "setup pull incomplete")

        // Re-download everything (full re-pull of every row) + a plain sync.
        h.server.resetLog()
        let saves = SaveCounter(h.context)
        await h.engine.resetPullWatermarks()
        let fullWrites = h.engine.lastRun?.modelWrites ?? -1
        let fullPulled = h.engine.lastRun?.pulled ?? 0
        await h.engine.syncNow()
        saves.stop()
        try expect(fullPulled >= 620, "full re-pull only saw \(fullPulled) rows")
        try expect(fullWrites == 0 && h.engine.lastRun?.modelWrites == 0, "writes: \(fullWrites), then \(h.engine.lastRun?.modelWrites ?? -1)")
        try expect(saves.saves == 0, "\(saves.saves) context saves")
        let dataPosts = h.server.posts.filter { $0.table != SupabaseTable.kioskStatus }
        try expect(dataPosts.isEmpty, "\(dataPosts.count) data POSTs after an unchanged pull")
        return "re-read \(fullPulled) rows, 0 writes, 0 saves"
    }

    // MARK: (d) punch arriving before its employee

    static func punchBeforeEmployee() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server)
        let present = h.server.seedEmployee(tag: "HERE", first: "Present", at: start)
        let late = h.server.seedEmployee(tag: "LATE", first: "Late", at: start + 1_000)
        h.server.hide(late)
        let p0 = h.server.seedPunch(employee: present, clockIn: Date().addingTimeInterval(-9000), at: start + 10_000)
        let p1 = h.server.seedPunch(employee: late, clockIn: Date().addingTimeInterval(-8000), at: start + 20_000)
        let p2 = h.server.seedPunch(employee: present, clockIn: Date().addingTimeInterval(-7000), at: start + 30_000)
        _ = p2

        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 2, "run 1 punches = \(try h.count(PunchLog.self))")
        let skipped = h.engine.persisted.skipped
        try expect(skipped.count == 1 && skipped[0].rowID == p1 && skipped[0].reason == .missingEmployee,
                   "skipped = \(skipped.map { "\($0.rowID.uuidString.prefix(8)) \($0.reason)" })")
        let wm = h.engine.persisted.watermarks[SupabaseTable.punches]
        try expect(wm?.id == p0, "watermark moved past the deferred punch (at \(wm?.id.uuidString.prefix(8) ?? "nil"))")
        try expect((h.engine.lastRun?.deferred ?? 0) == 1, "deferred count \(h.engine.lastRun?.deferred ?? -1)")

        // The employee shows up later (committed after we read employees).
        h.server.unhide(late)
        h.server.restamp(SupabaseTable.employees, late)
        h.server.advanceClock(seconds: 1)
        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 3, "run 2 punches = \(try h.count(PunchLog.self))")
        try expect(h.engine.persisted.skipped.isEmpty, "still skipped: \(h.engine.persisted.skipped.count)")
        try expectWatermark(h, SupabaseTable.punches)
        return "deferred once, applied on the next run"
    }

    // MARK: (e) one rejected row is quarantined; the rest upload

    static func quarantine() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let employee = Employee(rfidTag: "Q-CARD", firstName: "Quinn", lastName: "Row", email: "q@example.invalid", photoFileName: "")
        h.context.insert(employee)
        var punches: [PunchLog] = []
        for i in 0..<30 {
            let log = PunchLog(employee: employee, clockInTime: Date().addingTimeInterval(Double(-i) * 7200))
            h.context.insert(log)
            punches.append(log)
        }
        let orphan = PunchLog(employee: nil, clockInTime: Date().addingTimeInterval(-99_000))
        h.context.insert(orphan)
        try h.context.save()
        let bad = punches[17].id
        h.server.reject(bad, status: 409, body: #"{"code":"23505","message":"duplicate key value violates unique constraint"}"#)

        await h.engine.syncNow()

        let serverPunches = h.server.rows(SupabaseTable.punches)
        try expect(serverPunches.count == 29 && serverPunches[bad] == nil, "server has \(serverPunches.count) punches")
        let held = h.engine.persisted.quarantine
        try expect(held.count == 1 && held[0].rowID == bad && held[0].status == 409 && held[0].table == SupabaseTable.punches,
                   "quarantine = \(held.map { "\($0.table) \($0.rowID.uuidString.prefix(8)) \($0.status)" })")
        try expect(punches[17].needsSync, "bad row lost its dirty flag")
        try expect(punches.enumerated().allSatisfy { $0.offset == 17 || !$0.element.needsSync }, "good rows still dirty")
        try expect(!gets(h, SupabaseTable.employees).isEmpty && !gets(h, SupabaseTable.punches).isEmpty
                   && !gets(h, SupabaseTable.messages).isEmpty, "pull did not run")
        guard let beat = h.server.heartbeats.last, let detail = beat["detail"] as? [String: Any] else {
            throw Failure(why: "no heartbeat")
        }
        try expect(detail["run_outcome"] as? String == "partial", "heartbeat outcome \(detail["run_outcome"] ?? "nil")")
        try expect(detail["quarantined"] as? Int == 1, "heartbeat quarantined \(detail["quarantined"] ?? "nil")")
        try expect(detail["failing_stage"] as? String == "push.punches", "failing_stage \(detail["failing_stage"] ?? "nil")")
        try expect(h.engine.pending.punches == 0 && h.engine.pending.orphanPunches == 1,
                   "pending punches \(h.engine.pending.punches), orphans \(h.engine.pending.orphanPunches)")
        try expect(h.engine.health.state == .needsAttention, "health \(h.engine.health.state)")
        let bisectPosts = h.server.requests.filter { $0.method == "POST" && $0.table == SupabaseTable.punches }.count

        // The server starts accepting it: a manual sync releases it.
        h.server.accept(bad)
        await h.engine.syncNow()
        try expect(h.engine.persisted.quarantine.isEmpty, "still quarantined after fix")
        try expect(h.server.rows(SupabaseTable.punches).count == 30, "server has \(h.server.rows(SupabaseTable.punches).count) after retry")
        try expect(!punches[17].needsSync, "released row still dirty")
        return "29/30 uploaded with \(bisectPosts) punch POSTs; released on retry"
    }

    // MARK: (e2) failing push stage: pull and heartbeat still run, error reported

    static func stageFailure() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        h.server.seedEmployee(tag: "S-1", first: "Remote")
        let employee = Employee(rfidTag: "S-2", firstName: "Local", lastName: "Kiosk", email: "", photoFileName: "")
        h.context.insert(employee)
        h.context.insert(PunchLog(employee: employee, clockInTime: Date()))
        try h.context.save()
        h.server.failPosts(to: SupabaseTable.punches, status: 503)

        await h.engine.syncNow()
        let report = h.engine.lastRun
        try expect(report?.outcome == .partial, "outcome \(String(describing: report?.outcome))")
        try expect(report?.failures.first?.stage == .pushPunches, "failures \(report?.failures ?? [])")
        let attempts = h.server.requests.filter { $0.method == "POST" && $0.table == SupabaseTable.punches }.count
        try expect(attempts == SupabaseAPI.maxAttempts, "\(attempts) POST attempts, expected \(SupabaseAPI.maxAttempts)")
        try expect(try h.count(Employee.self) == 2, "pull did not bring the remote employee")
        try expect(h.engine.persisted.quarantine.isEmpty, "a 503 quarantined rows")
        guard let detail = h.server.heartbeats.last?["detail"] as? [String: Any] else { throw Failure(why: "no heartbeat") }
        try expect(detail["failing_stage"] as? String == "push.punches", "failing_stage \(detail["failing_stage"] ?? "nil")")
        try expect((detail["last_error"] as? String)?.contains("503") == true, "last_error \(detail["last_error"] ?? "nil")")
        try expect(detail["consecutive_failures"] as? Int == 1, "consecutive_failures \(detail["consecutive_failures"] ?? "nil")")
        try expect((detail["oldest_pending_age_s"] as? Int) != nil, "oldest_pending_age_s missing")
        try expect(detail["device_model"] as? String != nil && detail["os_version"] as? String != nil, "device fields missing")

        h.server.failPosts(to: SupabaseTable.punches, status: nil)
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .ok, "recovery outcome \(String(describing: h.engine.lastRun?.outcome))")
        try expect(h.engine.persisted.consecutiveFailures == 0, "consecutive failures not reset")
        return "pull + heartbeat ran; recovered next run"
    }

    // MARK: (f) remote tag collision → conflict, no push

    static func rfidConflict() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let x = h.server.seedEmployee(tag: "OLD-X", first: "Xena")
        let y = h.server.seedEmployee(tag: "CARD-1", first: "Yara")
        await h.engine.syncNow()
        try expect(try h.count(Employee.self) == 2, "setup")

        h.server.edit(SupabaseTable.employees, x, "rfid_tag", "CARD-1") // portal gives X the card Y holds here
        h.server.resetLog()
        await h.engine.syncNow()
        guard let localX = EmployeeLookup.byID(x, in: h.context), let localY = EmployeeLookup.byID(y, in: h.context) else {
            throw Failure(why: "employees missing")
        }
        let conflicts = h.engine.persisted.conflicts
        try expect(conflicts.count == 1 && conflicts[0].employeeID == x && conflicts[0].remoteTag == "CARD-1" && conflicts[0].holderID == y,
                   "conflicts = \(conflicts.map { "\($0.employeeName) \($0.remoteTag) held by \($0.holderName)" })")
        try expect(localX.rfidTag == "OLD-X" && !localX.needsSync, "X tag \(localX.rfidTag), dirty \(localX.needsSync)")
        try expect(h.server.posts.filter { $0.table == SupabaseTable.employees }.isEmpty, "employee was pushed")
        try expect(h.server.rows(SupabaseTable.employees)[x]?["rfid_tag"] as? String == "CARD-1", "server tag overwritten")

        // An unrelated local edit must push the *server's* card number.
        localX.firstName = "Xenia"
        localX.markDirty()
        try h.context.save()
        h.server.resetLog()
        await h.engine.syncNow()
        let pushedX = h.server.posts.filter { $0.table == SupabaseTable.employees }.flatMap(\.rows)
            .first { ($0["id"] as? String)?.lowercased() == x.uuidString.lowercased() }
        try expect(pushedX?["rfid_tag"] as? String == "CARD-1", "pushed tag \(pushedX?["rfid_tag"] ?? "nil")")
        try expect(h.server.rows(SupabaseTable.employees)[x]?["first_name"] as? String == "Xenia", "edit not uploaded")

        // Y's card changes in the portal → the sides can agree → auto-clear.
        h.server.edit(SupabaseTable.employees, y, "rfid_tag", "CARD-2")
        await h.engine.syncNow()
        try expect(localY.rfidTag == "CARD-2" && localX.rfidTag == "CARD-1", "after release X=\(localX.rfidTag) Y=\(localY.rfidTag)")
        try expect(h.engine.persisted.conflicts.isEmpty, "conflict not cleared")
        try expect(!localX.needsSync, "X dirty after reconcile")

        // New remote employee whose card is held locally: placeholder + conflict, no push.
        let z = h.server.seedEmployee(tag: "CARD-2", first: "Zoe")
        h.server.resetLog()
        await h.engine.syncNow()
        let localZ = EmployeeLookup.byID(z, in: h.context)
        try expect(localZ?.rfidTag.hasPrefix(Employee.pendingTagPrefix) == true, "Z tag \(localZ?.rfidTag ?? "nil")")
        try expect(h.engine.persisted.conflicts.map(\.employeeID) == [z], "Z conflict missing")
        try expect(h.server.posts.filter { $0.table == SupabaseTable.employees }.isEmpty, "Z was pushed")
        return "recorded, server tag preserved on push, auto-cleared"
    }

    // MARK: (g) transport failure keeps the session, reports offline

    static func transportFailure() async throws -> String? {
        let server = FakeSupabaseServer()
        let session = server.issueSession()
        let h = Harness(server: server) { creds, server in
            creds.email = server.email
            creds.set(server.password, for: .password)
            creds.set(session.access, for: .accessToken)
            creds.set(session.refresh, for: .refreshToken)
            creds.tokenExpiresAt = Date().addingTimeInterval(-60) // forces a refresh
        }
        defer { h.cleanup() }
        let local = Employee(rfidTag: "G", firstName: "G", lastName: "G", email: "", photoFileName: "")
        h.context.insert(local)
        h.context.insert(PunchLog(employee: local, clockInTime: Date()))
        try h.context.save()

        server.offline = true
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .offline, "outcome \(String(describing: h.engine.lastRun?.outcome))")
        try expect(h.engine.health.state == .offline, "health \(h.engine.health.state)")
        try expect(h.credentials.string(.refreshToken) == session.refresh && h.credentials.string(.accessToken) == session.access,
                   "session cleared by a transport error")
        try expect(h.engine.authFailureCount == 0 && !h.engine.isAuthCoolingDown, "auth back-off engaged")
        try expect(h.engine.persisted.lastFailures.isEmpty && h.engine.persisted.consecutiveFailures == 0,
                   "offline recorded as an error: \(h.engine.persisted.lastFailures)")

        server.offline = false
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .ok, "recovery outcome \(String(describing: h.engine.lastRun?.outcome)) \(h.engine.lastRun?.failures ?? [])")
        try expect(server.grants == ["refresh_token"], "grants used: \(server.grants)")
        try expect(server.rows(SupabaseTable.punches).count == 1, "queued punch not uploaded")
        return "offline → refresh token reused on recovery"
    }

    // MARK: (g2) mistyped new password

    static func badNewPassword() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .ok, "setup")
        let refreshBefore = h.credentials.string(.refreshToken)

        await h.engine.signIn(email: h.server.email, password: "typo")
        try expect(h.engine.signInError != nil, "no sign-in error shown")
        try expect(h.engine.authFailureCount == 0 && !h.engine.isAuthCoolingDown, "back-off triggered by a typo")
        try expect(h.credentials.string(.password) == h.server.password, "stored password replaced")
        try expect(h.credentials.string(.refreshToken) == refreshBefore, "session replaced")
        try expect(h.engine.health.state == .healthy, "health \(h.engine.health.state)")
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .ok, "sync after typo: \(String(describing: h.engine.lastRun?.outcome))")
        return nil
    }

    // MARK: (g3) 429 with Retry-After

    static func retryAfter() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        h.server.seedEmployee(tag: "R", first: "Retry")
        await h.engine.syncNow() // sign in first so the scripted 429 hits PostgREST
        h.server.script("GET", SupabaseTable.employees, status: 429, retryAfter: "7")
        h.server.script("GET", SupabaseTable.employees, status: 503)
        await h.engine.syncNow()
        let delays = await h.sleeps.delays
        try expect(h.engine.lastRun?.outcome == .ok, "outcome \(String(describing: h.engine.lastRun?.outcome)) \(h.engine.lastRun?.failures ?? [])")
        try expect(delays.first == 7 && delays.count == 2, "sleeps \(delays)")
        return "slept \(delays.map { String(format: "%.1fs", $0) })"
    }

    // MARK: (h) Keychain migration

    static func keychainMigration() async throws -> String? {
        let keychain = KeychainStore(service: "com.fez.LSP-Time-Clock.selftest.\(UUID().uuidString)")
        let suite = "lsp.selftest.keychain.\(UUID().uuidString)"
        defer {
            for key in CredentialKey.allCases { _ = keychain.delete(key.rawValue) }
            UserDefaults().removePersistentDomain(forName: suite)
        }
        if case .failure(let failure) = keychain.write("probe", account: "probe") {
            throw Skip(why: "Keychain unavailable in this simulator: \(failure.message)")
        }
        _ = keychain.delete("probe")

        let store = CredentialStore(keychain: keychain, defaultsSuite: suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("legacy-password", forKey: CredentialKey.password.rawValue)
        defaults.set("legacy-refresh", forKey: CredentialKey.refreshToken.rawValue)

        let outcomes = store.migrateFromUserDefaults()
        try expect(outcomes[.password] == .migrated && outcomes[.refreshToken] == .migrated, "outcomes \(outcomes)")
        try expect(outcomes[.accessToken] == .nothingToMigrate, "access outcome \(String(describing: outcomes[.accessToken]))")
        try expect(defaults.string(forKey: CredentialKey.password.rawValue) == nil, "UserDefaults copy not removed")
        guard case .success(let stored?) = keychain.read(CredentialKey.password.rawValue) else {
            throw Failure(why: "Keychain read-back failed")
        }
        try expect(stored == "legacy-password", "Keychain has \(stored)")
        try expect(store.string(.password) == "legacy-password" && store.string(.refreshToken) == "legacy-refresh", "store read")
        try expect(store.location(of: .password) == .keychain, "location \(store.location(of: .password))")

        // Idempotent second launch; a later write stays in the Keychain.
        let again = store.migrateFromUserDefaults()
        try expect(again.values.allSatisfy { $0 == .nothingToMigrate }, "second migration \(again)")
        try expect(store.set("new-password", for: .password) == .keychain, "write did not land in Keychain")
        try expect(store.string(.password) == "new-password", "read after write")

        // Fallback path: with the Keychain disabled, writes keep working from
        // UserDefaults and win over the (older) Keychain copy.
        let noKeychain = CredentialStore(keychain: nil, defaultsSuite: suite)
        try expect(noKeychain.set("fallback", for: .password) == .userDefaults, "fallback write")
        try expect(store.string(.password) == "fallback", "UserDefaults fallback not preferred on read")
        return "migrated, verified, UserDefaults copy removed"
    }

    // MARK: (i) kiosk id selection

    static func kioskIdentity() async throws -> String? {
        let existingSuite = "lsp.selftest.id.\(UUID().uuidString)"
        let freshSuite = "lsp.selftest.id.\(UUID().uuidString)"
        defer {
            UserDefaults().removePersistentDomain(forName: existingSuite)
            UserDefaults().removePersistentDomain(forName: freshSuite)
        }
        let existing = CredentialStore(keychain: nil, defaultsSuite: existingSuite)
        existing.set("pw", for: .password)
        let existingID = KioskIdentity.resolve(defaults: existing.defaults)
        try expect(existingID == KioskIdentity.legacyID, "existing install got \(existingID)")

        let fresh = CredentialStore(keychain: nil, defaultsSuite: freshSuite)
        let freshID = KioskIdentity.resolve(defaults: fresh.defaults)
        try expect(freshID != KioskIdentity.legacyID && freshID.hasPrefix("ipad-"), "fresh install got \(freshID)")
        // Persisted: typing a password later must not flip it to the legacy id.
        fresh.set("pw", for: .password)
        let again = KioskIdentity.resolve(defaults: fresh.defaults)
        try expect(again == freshID, "id changed after configuring: \(again)")
        return "existing → \(existingID), fresh → \(freshID)"
    }

    // MARK: (i2) reinstall with a leftover Keychain secret but no legacy defaults

    static func kioskIdentityLeftoverKeychain() async throws -> String? {
        let keychain = KeychainStore(service: "com.fez.LSP-Time-Clock.selftest.\(UUID().uuidString)")
        let suite = "lsp.selftest.id.\(UUID().uuidString)"
        defer {
            for key in CredentialKey.allCases { _ = keychain.delete(key.rawValue) }
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let store = CredentialStore(keychain: keychain, defaultsSuite: suite)
        let location = store.set("left-over-password", for: .password)
        let id = KioskIdentity.resolve(defaults: store.defaults)
        try expect(id != KioskIdentity.legacyID && id.hasPrefix("ipad-"), "reinstall claimed \(id)")
        return location == .keychain
            ? "secret in Keychain, no legacy defaults → \(id)"
            : "Keychain refused the write (secret landed in defaults under a non-legacy suite) → \(id)"
    }

    // MARK: Helpers for the follow-up scenarios

    /// Employees whose `isCurrentlyClockedIn` disagrees with their saved punches.
    private static func clockedInMismatches(_ h: Harness) throws -> [String] {
        try h.context.fetch(FetchDescriptor<Employee>()).compactMap { employee in
            let open = employee.punchLogs.contains { $0.isOpen }
            return employee.isCurrentlyClockedIn == open ? nil : "\(employee.firstName)(flag \(employee.isCurrentlyClockedIn), open \(open))"
        }
    }

    private static func punch(_ id: UUID, in h: Harness) throws -> PunchLog? {
        var descriptor = FetchDescriptor<PunchLog>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try h.context.fetch(descriptor).first
    }

    // MARK: (j) clocked-in flags stay right wherever a pull stops

    static func partialPullClockedIn() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let start = base(h.server)
        let e1 = h.server.seedEmployee(tag: "J1", first: "Ana", at: start)
        let e2 = h.server.seedEmployee(tag: "J2", first: "Bea", at: start + 1_000)
        let e3 = h.server.seedEmployee(tag: "J3", first: "Cy", at: start + 2_000)
        let owners = [e1, e2, e3]
        var openE1 = UUID()
        for i in 0..<1200 {
            let isOpen = i == 9 || i == 1099 // i=9 → e1 (page 1); i=1099 → e2 (page 3)
            let id = h.server.seedPunch(employee: owners[i % 3],
                                        clockIn: isOpen ? Date().addingTimeInterval(-1800) : Date().addingTimeInterval(Double(-i - 10) * 3600),
                                        open: isOpen, at: start + 10_000 + Int64(i) * 1_000)
            if i == 9 { openE1 = id }
        }
        h.server.advanceClock(seconds: 5)

        // Network drops after the first punch page (which holds e1's open shift).
        h.server.goOffline(afterGets: 1, on: SupabaseTable.punches)
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .offline, "run 1 outcome \(String(describing: h.engine.lastRun?.outcome))")
        try expect(try h.count(PunchLog.self) == 500, "run 1 saved \(try h.count(PunchLog.self)) punches")
        var mismatches = try clockedInMismatches(h)
        try expect(mismatches.isEmpty, "after interrupted pull: \(mismatches)")
        try expect(EmployeeLookup.byID(e1, in: h.context)?.isCurrentlyClockedIn == true, "e1 not clocked in after its page saved")

        h.server.offline = false
        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 1200, "run 2 punches \(try h.count(PunchLog.self))")
        mismatches = try clockedInMismatches(h)
        try expect(mismatches.isEmpty, "after completed pull: \(mismatches)")
        try expect(EmployeeLookup.byID(e2, in: h.context)?.isCurrentlyClockedIn == true, "e2 not clocked in")

        // Let the watermark settle so the next pull starts strictly after it.
        h.server.advanceClock(seconds: 120)
        await h.engine.syncNow()

        // Portal force-outs e1, then 600 more punches arrive; the pull is cut
        // off after the page that holds the force-out.
        h.server.edit(SupabaseTable.punches, openE1, "clock_out_at", SupabaseDate.string(from: Date()))
        for i in 0..<600 {
            h.server.seedPunch(employee: e3, clockIn: Date().addingTimeInterval(Double(-i - 5000) * 3600))
        }
        h.server.goOffline(afterGets: 1, on: SupabaseTable.punches)
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.outcome == .offline, "run 4 outcome \(String(describing: h.engine.lastRun?.outcome))")
        try expect(try punch(openE1, in: h)?.clockOutTime != nil, "force-out page not saved")
        mismatches = try clockedInMismatches(h)
        try expect(mismatches.isEmpty, "after interrupted force-out pull: \(mismatches)")
        try expect(EmployeeLookup.byID(e1, in: h.context)?.isCurrentlyClockedIn == false, "e1 still clocked in after force-out")

        h.server.offline = false
        await h.engine.syncNow()
        try expect(try h.count(PunchLog.self) == 1800, "final punches \(try h.count(PunchLog.self))")
        try expect(try clockedInMismatches(h).isEmpty, "final mismatches")
        return "consistent at all 4 stops"
    }

    // MARK: (e3) ≥ 8 scattered bad rows in one batch: every run makes progress

    static func scatteredBadRows() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let employee = Employee(rfidTag: "SC", firstName: "Scatter", lastName: "Row", email: "", photoFileName: "")
        h.context.insert(employee)
        var punches: [PunchLog] = []
        for i in 0..<200 {
            let log = PunchLog(employee: employee, clockInTime: Date().addingTimeInterval(Double(-i) * 3600))
            h.context.insert(log)
            punches.append(log)
        }
        try h.context.save()
        let badIndexes = [5, 30, 61, 90, 111, 140, 170, 199]
        let bad = Set(badIndexes.map { punches[$0].id })
        for id in bad { h.server.reject(id, status: 400, body: #"{"code":"23514","message":"violates check constraint"}"#) }

        var history: [String] = []
        var lastProgress = (-1, -1)
        for run in 1...6 {
            await h.engine.syncNow()
            let uploaded = h.server.rows(SupabaseTable.punches).count
            let held = h.engine.persisted.quarantine.filter { $0.table == SupabaseTable.punches }.count
            history.append("\(uploaded)/\(held)")
            try expect(uploaded > lastProgress.0 || held > lastProgress.1, "run \(run) made no progress: \(history)")
            lastProgress = (uploaded, held)
            if uploaded == 192 && held == 8 { break }
        }
        try expect(lastProgress == (192, 8), "did not finish in 6 runs: \(history)")
        try expect(Set(h.engine.persisted.quarantine.map(\.rowID)) == bad, "wrong rows held")
        try expect(punches.filter { !bad.contains($0.id) }.allSatisfy { !$0.needsSync }, "good rows still dirty")
        // A further run is clean apart from the held rows.
        await h.engine.syncNow()
        try expect(h.engine.lastRun?.unresolvedRows == 0, "still unresolved rows")
        return "uploaded/held per run: \(history.joined(separator: " → "))"
    }

    // MARK: (e4) punches whose employee is rejected or unsent are not sent

    static func punchesWaitForEmployee() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let rejected = Employee(rfidTag: "RJ", firstName: "Rejected", lastName: "Emp", email: "", photoFileName: "")
        h.context.insert(rejected)
        for i in 0..<5 { h.context.insert(PunchLog(employee: rejected, clockInTime: Date().addingTimeInterval(Double(-i) * 3600))) }
        try h.context.save()
        h.server.reject(rejected.id, status: 400, body: #"{"code":"23514","message":"bad email"}"#)

        await h.engine.syncNow()
        let punchPosts = h.server.requests.filter { $0.method == "POST" && $0.table == SupabaseTable.punches }
        try expect(punchPosts.isEmpty, "\(punchPosts.count) punch POSTs while the employee is rejected")
        let held = h.engine.persisted.quarantine
        try expect(held.count == 1 && held[0].table == SupabaseTable.employees, "held: \(held.map(\.table))")
        try expect(h.engine.lastRun?.waitingOnEmployee == 5, "waitingOnEmployee \(h.engine.lastRun?.waitingOnEmployee ?? -1)")

        // The server starts accepting the employee: one manual sync uploads
        // the employee and then, in the same run, its punches.
        h.server.accept(rejected.id)
        await h.engine.syncNow()
        try expect(h.engine.persisted.quarantine.isEmpty, "still held: \(h.engine.persisted.quarantine.map(\.table))")
        try expect(h.server.rows(SupabaseTable.punches).count == 5, "server punches \(h.server.rows(SupabaseTable.punches).count)")

        // Employee upload fails outright (503): its punches wait, nothing is held.
        let unsent = Employee(rfidTag: "UN", firstName: "Unsent", lastName: "Emp", email: "", photoFileName: "")
        h.context.insert(unsent)
        h.context.insert(PunchLog(employee: unsent, clockInTime: Date()))
        try h.context.save()
        h.server.failPosts(to: SupabaseTable.employees, status: 503)
        h.server.resetLog()
        await h.engine.syncNow()
        try expect(h.server.requests.filter { $0.method == "POST" && $0.table == SupabaseTable.punches }.isEmpty, "punch sent before its employee")
        try expect(h.engine.persisted.quarantine.isEmpty, "a 503 held rows")
        h.server.failPosts(to: SupabaseTable.employees, status: nil)
        await h.engine.syncNow()
        try expect(h.server.rows(SupabaseTable.punches).count == 6, "punch for recovered employee not uploaded")
        return "no FK 409s; uploaded right after the employee"
    }

    // MARK: (k) failed push + pull must not overwrite an unsent local edit

    static func failedPushKeepsLocal() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let employee = h.server.seedEmployee(tag: "K1", first: "Kai")
        let punchID = h.server.seedPunch(employee: employee, clockIn: Date().addingTimeInterval(-4 * 3600))
        await h.engine.syncNow()
        guard let local = try punch(punchID, in: h) else { throw Failure(why: "setup pull") }

        // Local clock-out correction, not yet uploaded…
        let localOut = Date().addingTimeInterval(-600)
        local.clockOutTime = localOut
        local.actualClassesTaught = 3
        local.markDirty()
        try h.context.save()
        // …while the portal writes a newer version of the same punch.
        h.server.advanceClock(seconds: 3 * 3600)
        h.server.edit(SupabaseTable.punches, punchID, "actual_classes_taught", 0)
        h.server.edit(SupabaseTable.punches, punchID, "clock_out_at", SupabaseDate.string(from: Date().addingTimeInterval(-3 * 3600)))
        h.server.failPosts(to: SupabaseTable.punches, status: 503)

        await h.engine.syncNow()
        try expect(local.clockOutTime == localOut && local.actualClassesTaught == 3, "local edit overwritten: out \(String(describing: local.clockOutTime)), classes \(local.actualClassesTaught)")
        try expect(local.needsSync, "dirty flag cleared by the pull")
        try expect((h.engine.lastRun?.keptLocal ?? 0) >= 1, "keptLocal \(h.engine.lastRun?.keptLocal ?? -1)")

        h.server.failPosts(to: SupabaseTable.punches, status: nil)
        await h.engine.syncNow()
        try expect(h.server.rows(SupabaseTable.punches)[punchID]?["actual_classes_taught"] as? Int == 3, "local edit not uploaded")
        try expect(!local.needsSync, "still dirty after upload")
        return nil
    }

    // MARK: (l) a pending local deletion is not resurrected by a full re-download

    static func pendingDeletionNotResurrected() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        let employee = h.server.seedEmployee(tag: "L1", first: "Lia")
        let punchID = h.server.seedPunch(employee: employee, clockIn: Date().addingTimeInterval(-7200))
        await h.engine.syncNow()
        guard let local = try punch(punchID, in: h) else { throw Failure(why: "setup pull") }

        SyncDeletionQueue.enqueuePunch(local, in: h.context)
        h.context.delete(local)
        try h.context.save()
        h.server.failPatches(to: SupabaseTable.punches, status: 503)

        await h.engine.resetPullWatermarks()
        try expect(try punch(punchID, in: h) == nil, "deleted punch resurrected by re-download")
        try expect(try h.count(PendingDeletion.self) == 1, "tombstone lost")

        h.server.failPatches(to: SupabaseTable.punches, status: nil)
        await h.engine.syncNow()
        try expect(!(h.server.rows(SupabaseTable.punches)[punchID]?["deleted_at"] is NSNull), "server row not tombstoned")
        try expect(try h.count(PendingDeletion.self) == 0, "tombstone not cleared")
        try expect(try punch(punchID, in: h) == nil, "punch came back after the deletion uploaded")
        return nil
    }

    // MARK: (m) first-ever failed run is not "healthy"

    static func firstFailedRunNotHealthy() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        try expect(h.engine.health.state != .healthy, "healthy before any sync: \(h.engine.health.message)")
        for _ in 0..<SupabaseAPI.maxAttempts { h.server.script("GET", SupabaseTable.employees, status: 500) }
        await h.engine.syncNow()
        try expect(h.engine.persisted.lastSuccessAt == nil, "lastSuccessAt set by a failed run")
        try expect(h.engine.health.state == .needsAttention, "health \(h.engine.health.state): \(h.engine.health.message)")
        let message = h.engine.health.message

        await h.engine.syncNow()
        try expect(h.engine.health.state == .healthy, "after a good run: \(h.engine.health.state) \(h.engine.health.message)")
        return "\"\(message)\""
    }

    // MARK: (n) shift tasks: decode, applicability, defaults, done-by

    static func shiftTaskRules() async throws -> String? {
        let punch = UUID()
        let today = ShiftTasks.chicagoDay(Date())
        let json = """
        { "ok": true, "today": "\(today)", "extra": { "new": 1 },
          "assigned": [
            { "key": "A1", "text": "Unlock doors", "when": "opening", "time": "08:00", "part": "opening" },
            { "key": "a2", "text": "Wipe mats", "when": null, "part": "cleaning", "group_title": "Studio A", "note": "Use the blue spray" },
            { "key": "a3", "text": "Lock up", "part": "closing" },
            { "key": "a4", "text": "  " },
            "not an object",
            { "key": "a5", "text": "Restock towels", "when": null, "time": "13:05", "unknown": [1, 2] }
          ],
          "day": [ { "key": "a2", "name": "Ana R.", "at": "2026-12-06T15:12:00.123456+00:00" },
                   { "key": "a2", "name": "Old", "at": "2026-12-06T14:00:00Z" } ],
          "runs": [ { "punch_id": "\(punch.uuidString.lowercased())", "parts": ["closing"], "ticked": ["a5"], "submitted_at": null },
                    { "punch_id": "nope" } ] }
        """
        guard let plan = ShiftTasks.decodePlan(Data(json.utf8)) else { throw Failure(why: "valid plan did not decode") }
        try expect(plan.assigned.map(\.key) == ["a1", "a2", "a3", "a5"], "keys \(plan.assigned.map(\.key))")
        try expect(plan.assigned[2].when == "closing", "missing when should fall back to part")
        try expect(plan.runs.count == 1 && plan.runs[0].parts == ["closing"], "runs \(plan.runs)")
        try expect(ShiftTasks.isUsable(plan), "today's plan not usable")
        var stale = plan
        stale.today = "2000-01-01"
        try expect(!ShiftTasks.isUsable(stale), "old plan usable")

        for bad in [#"{"ok":false,"reason":"forbidden"}"#, #"{"ok":true}"#, #"[]"#, "<html>404</html>", #"{"ok":true,"today":"6 Dec"}"#] {
            try expect(ShiftTasks.decodePlan(Data(bad.utf8)) == nil, "decoded junk: \(bad)")
        }

        let keys = { (o: Bool, c: Bool) in ShiftTasks.applicable(plan.assigned, opened: o, closing: c).map(\.key) }
        try expect(keys(false, false) == ["a2", "a5"], "neither: \(keys(false, false))")
        try expect(keys(true, false) == ["a1", "a2", "a5"], "opened: \(keys(true, false))")
        try expect(keys(false, true) == ["a2", "a3", "a5"], "closing: \(keys(false, true))")

        let someone = UUID()
        var personal = plan.assigned
        personal[1].employeeID = someone
        let mine = { (id: UUID?) in ShiftTasks.applicable(personal, opened: false, closing: false, employeeID: id).map(\.key) }
        try expect(mine(someone) == ["a2", "a5"], "own personal task missing: \(mine(someone))")
        try expect(mine(UUID()) == ["a5"] && mine(nil) == ["a5"], "someone else's personal task shown")

        let fromRun = ShiftTasks.defaultParts(run: plan.runs[0], isEarliestCoordinatorToday: true, otherCoordinatorsOnClock: 2)
        try expect(fromRun == (false, true), "run parts should win: \(fromRun)")
        let local = ShiftTasks.defaultParts(run: nil, isEarliestCoordinatorToday: true, otherCoordinatorsOnClock: 1)
        try expect(local == (true, false), "local defaults \(local)")

        let board = ShiftTasksBoard(plan: plan, punchID: punch, opened: true, closing: false)
        try expect(board.rows.first { $0.id == "a2" }?.done?.name == "Ana R.", "latest day entry should win")
        try expect(board.rows.first { $0.id == "a5" }?.done != nil, "own run tick should show done")
        try expect(board.doneCount(ticked: ["a1"]) == 3 && board.openCount(ticked: []) == 1, "counts")
        try expect(board.tickedHere(["a1", "a2", "zz"]) == ["a1"], "ticked here \(board.tickedHere(["a1", "a2", "zz"]))")

        try expect(ShiftTasks.detailLine(plan.assigned[1]) == "Studio A · Use the blue spray", "detail \(ShiftTasks.detailLine(plan.assigned[1]) ?? "nil")")
        try expect(ShiftTasks.displayTime("08:00") == "8:00 AM" && ShiftTasks.displayTime("13:05") == "1:05 PM"
                   && ShiftTasks.displayTime("00:30") == "12:30 AM" && ShiftTasks.displayTime("x") == nil, "times")
        try expect(ShiftTasks.cleanNote("  \n ") == nil && ShiftTasks.cleanNote(String(repeating: "x", count: 2_000))?.count == 1_500, "note")

        try expect(ShiftTasks.signoffOutcome(Data(#"{"ok":true,"already":true}"#.utf8)) == .accepted, "ok")
        try expect(ShiftTasks.signoffOutcome(Data(#"{"ok":false,"reason":"bad-punch"}"#.utf8)) == .rejected("bad-punch"), "bad-punch")
        try expect(ShiftTasks.signoffOutcome(Data(#"{"ok":false,"reason":"forbidden"}"#.utf8)) == .retryLater, "forbidden")
        try expect(ShiftTasks.signoffOutcome(Data("junk".utf8)) == .retryLater, "junk")
        return nil
    }

    // MARK: (n2) RPCs not deployed: sign-off stays queued, run stays clean

    static func shiftTasksMissingRPC() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        h.server.script("POST", SupabaseRPC.shiftPlan, status: 404)
        h.server.script("POST", SupabaseRPC.shiftSignoff, status: 404)
        let signoff = ShiftSignoff(punchID: UUID(), opened: true, closing: false, doneKeys: ["a1"], note: nil)
        h.context.insert(signoff)
        try h.context.save()
        await h.engine.syncNow()
        try expect(signoff.needsSync && signoff.rejectedReason == nil, "sign-off left the queue")
        try expect(h.engine.lastRun?.outcome == .ok, "outcome \(String(describing: h.engine.lastRun?.outcome)) failures \(h.engine.lastRun?.failures ?? [])")
        try expect(h.engine.shiftPlan == nil, "plan cached from a 404")
        return nil
    }

    // MARK: (n3-n7) idle overview, done today, URLs, clock-in, parts, demo

    private static func overviewPlan(employeeID: UUID, otherID: UUID, punch: UUID) -> ShiftPlan {
        func t(_ key: String, _ when: String?, employee: UUID? = nil, time: String? = nil) -> ShiftTask {
            ShiftTask(key: key, text: "Task \(key)", note: nil, time: time, when: when, part: nil, groupTitle: nil, employeeID: employee)
        }
        return ShiftPlan(
            today: ShiftTasks.chicagoDay(Date()),
            assigned: [
                t("c1", "closing"), t("s1", nil, time: "09:00"), t("o1", "opening"), t("s2", nil),
                t("p1", nil, employee: employeeID), t("o2", "opening"), t("p2", "closing", employee: otherID),
                t("s3", nil),
            ],
            day: [ShiftTaskDone(key: "o1", name: "Ana R.", at: Date()),
                  ShiftTaskDone(key: "p1", name: "Bea C.", at: Date())],
            runs: [ShiftTaskRun(punchID: UUID(), parts: ["opening"], ticked: ["s2"], submittedAt: nil),
                   ShiftTaskRun(punchID: punch, parts: [], ticked: ["s3"], submittedAt: nil)],
            fetchedAt: Date()
        )
    }

    static func shiftTasksOverview() async throws -> String? {
        let me = UUID(), other = UUID(), punch = UUID()
        let plan = overviewPlan(employeeID: me, otherID: other, punch: punch)
        let overview = ShiftTasksOverview(plan: plan)
        try expect(overview.sections.map(\.group) == [.opening, .shift, .closing], "groups \(overview.sections.map(\.group))")
        try expect(overview.sections.map(\.group.title) == ["Opening", "Every shift", "Closing"], "titles")
        try expect(overview.rows.map(\.id) == ["o1", "o2", "s1", "s2", "s3", "c1"], "order \(overview.rows.map(\.id))")
        try expect(!overview.rows.contains { $0.id.hasPrefix("p") }, "personal task listed")
        // o1 by the day list, s2 and s3 only through runs.
        try expect(overview.total == 6 && overview.doneCount == 3 && overview.openCount == 3,
                   "counts \(overview.total) \(overview.doneCount) \(overview.openCount)")
        try expect(overview.rows.first { $0.id == "s2" }?.done == ShiftTaskDone(key: "s2", name: nil, at: nil), "run-only tick")
        try expect(overview.nextOpen(limit: 2).map(\.id) == ["o2", "s1"], "next \(overview.nextOpen(limit: 2).map(\.id))")
        try expect(overview.nextOpen(limit: 9).map(\.id) == ["o2", "s1", "c1"], "next all")
        try expect(overview.progressLine == "3 of 6 done today", overview.progressLine)

        var onlyShift = plan
        onlyShift.assigned = plan.assigned.filter { $0.when == nil && $0.employeeID == nil }
        try expect(ShiftTasksOverview(plan: onlyShift).sections.map(\.group) == [.shift], "empty groups kept")
        var personalOnly = plan
        personalOnly.assigned = plan.assigned.filter { $0.employeeID != nil }
        try expect(ShiftTasksOverview.usable(personalOnly) == nil, "personal-only plan shown")
        var old = plan
        old.today = "2000-01-01"
        try expect(ShiftTasksOverview.usable(old) == nil && ShiftTasksOverview.usable(nil) == nil, "stale plan shown")
        try expect(ShiftTasksOverview.usable(plan) == overview, "usable plan")
        return nil
    }

    static func shiftTasksDoneTodayAndURLs() async throws -> String? {
        let punch = UUID()
        let plan = overviewPlan(employeeID: UUID(), otherID: UUID(), punch: punch)
        let done = ShiftTasks.doneToday(plan: plan)
        try expect(Set(done.keys) == ["o1", "p1", "s2", "s3"], "keys \(done.keys.sorted())")
        try expect(done["o1"]?.name == "Ana R." && done["s2"]?.name == nil && done["s2"]?.at == nil, "entries")
        // The day list wins over a run tick of the same key.
        var both = plan
        both.runs[0].ticked.append("o1")
        try expect(ShiftTasks.doneToday(plan: both)["o1"]?.name == "Ana R.", "day entry lost to a run")
        // doneBy still only counts this punch's own run.
        let mine = ShiftTasks.doneBy(plan: plan, punchID: punch)
        try expect(Set(mine.keys) == ["o1", "p1", "s3"], "doneBy \(mine.keys.sorted())")

        try expect(ShiftTasks.checklistURL().absoluteString == "https://latinasweatproject.com/checklist/", "base \(ShiftTasks.checklistURL())")
        let id = UUID(uuidString: "A1B2C3D4-0000-4000-8000-ABCDEF012345")!
        let personal = ShiftTasks.checklistURL(punchID: id).absoluteString
        try expect(personal == "https://latinasweatproject.com/checklist/?punch=a1b2c3d4-0000-4000-8000-abcdef012345", personal)
        return nil
    }

    static func shiftTasksClockIn() async throws -> String? {
        let me = UUID(), other = UUID(), punch = UUID()
        let plan = overviewPlan(employeeID: me, otherID: other, punch: punch)
        let opened = ShiftTasksClockIn(plan: plan, punchID: punch, employeeID: me, opened: true)
        try expect(opened.opening.map(\.id) == ["o1", "o2"], "opening \(opened.opening.map(\.id))")
        // Plan order is kept: the personal task stays where the lead put it.
        try expect(opened.shift.map(\.id) == ["s1", "s2", "p1", "s3"], "shift \(opened.shift.map(\.id))")
        try expect(opened.closing.map(\.id) == ["c1"], "closing \(opened.closing.map(\.id))")
        // Own run tick and the day list count; another run's tick does not.
        try expect(opened.shift.first { $0.id == "s3" }?.isDone == true, "own run tick")
        try expect(opened.shift.first { $0.id == "s2" }?.isDone == false, "other run tick counted")
        try expect(opened.shift.first { $0.id == "p1" }?.done?.name == "Bea C.", "personal done")

        let midDay = ShiftTasksClockIn(plan: plan, punchID: punch, employeeID: me, opened: false)
        try expect(midDay.opening.isEmpty && midDay.closing.map(\.id) == ["c1"], "not opened")
        let someoneElse = ShiftTasksClockIn(plan: plan, punchID: punch, employeeID: other, opened: false)
        try expect(!someoneElse.shift.contains { $0.id == "p1" }, "someone else's task shown")
        try expect(someoneElse.closing.map(\.id) == ["c1", "p2"], "own closing task \(someoneElse.closing.map(\.id))")
        let nobody = ShiftTasksClockIn(plan: plan, punchID: punch, employeeID: nil, opened: false)
        try expect(!nobody.shift.contains { $0.id == "p1" } && nobody.closing.map(\.id) == ["c1"], "no employee")
        return nil
    }

    static func shiftPartsNeverBoth() async throws -> String? {
        let bothRun = ShiftTaskRun(punchID: UUID(), parts: ["opening", "closing"], ticked: [], submittedAt: nil)
        try expect(ShiftTasks.defaultParts(run: bothRun, isEarliestCoordinatorToday: true, otherCoordinatorsOnClock: 0) == (false, true),
                   "both-parts run should read as closing")
        try expect(ShiftTasks.defaultParts(run: nil, isEarliestCoordinatorToday: true, otherCoordinatorsOnClock: 0) == (false, true),
                   "local both should be closing only")
        for run in [nil, bothRun] {
            for earliest in [false, true] {
                for others in [0, 1, 3] {
                    let parts = ShiftTasks.defaultParts(run: run, isEarliestCoordinatorToday: earliest, otherCoordinatorsOnClock: others)
                    try expect(!(parts.opened && parts.closing), "both true for \(String(describing: run)) \(earliest) \(others)")
                }
            }
        }
        try expect(ShiftPart(opened: true, closing: true) == .closing && ShiftPart(opened: false, closing: false) == .midDay
                   && ShiftPart(opened: true, closing: false) == .opening, "ShiftPart init")
        try expect(ShiftPart.allCases.allSatisfy { !($0.opened && $0.closing) }, "part with both")
        var form = ShiftTasksForm()
        form.part = .closing
        try expect(form.closing && !form.opened, "form flags")

        // Clock-in: opening from the earliest-punch rule, or from the run.
        try expect(ShiftTasks.opensAtClockIn(run: nil, isEarliestCoordinatorToday: true), "earliest opens")
        try expect(!ShiftTasks.opensAtClockIn(run: nil, isEarliestCoordinatorToday: false), "later does not open")
        try expect(!ShiftTasks.opensAtClockIn(run: bothRun, isEarliestCoordinatorToday: true), "both-parts run should not open")
        let openRun = ShiftTaskRun(punchID: UUID(), parts: ["opening"], ticked: [], submittedAt: nil)
        try expect(ShiftTasks.opensAtClockIn(run: openRun, isEarliestCoordinatorToday: false), "opening run")
        let midRun = ShiftTaskRun(punchID: UUID(), parts: [], ticked: [], submittedAt: nil)
        try expect(!ShiftTasks.opensAtClockIn(run: midRun, isEarliestCoordinatorToday: true), "mid-day run opens")

        // The store-backed rule: the first coordinator punch today opens.
        // Fixed times at the studio's midday, so this can't straddle
        // midnight.
        let now = chicagoDate(2026, 3, 10, 12, 0)
        let container = makeInMemoryContainer()
        let context = container.mainContext
        let employee = Employee(rfidTag: "selftest-parts", firstName: "Test", lastName: "Coordinator", email: "t@example.com",
                                photoFileName: "", isActive: true, profileRole: .coordinator)
        context.insert(employee)
        let first = PunchLog(employee: employee, clockInTime: now.addingTimeInterval(-60), shiftRole: .coordinator, scheduledClasses: 0)
        let second = PunchLog(employee: employee, clockInTime: now, shiftRole: .coordinator, scheduledClasses: 0)
        context.insert(first)
        context.insert(second)
        try context.save()
        try expect(ShiftTasks.isEarliestCoordinatorToday(first, in: context, now: now), "first not earliest")
        try expect(!ShiftTasks.isEarliestCoordinatorToday(second, in: context, now: now), "second earliest")
        try expect(ShiftTasks.opensAtClockIn(first, plan: nil, in: context, now: now)
                   && !ShiftTasks.opensAtClockIn(second, plan: nil, in: context, now: now),
                   "clock-in opening rule")
        return nil
    }

    /// A fixed wall-clock time in the studio's time zone.
    private static func chicagoDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        ShiftTasks.chicagoCalendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    static func shiftTasksDemoPlan() async throws -> String? {
        let bea = UUID()
        let now = chicagoDate(2026, 3, 10, 12, 0)
        let plan = ShiftTasksDemo.plan(now: now, coordinatorID: bea)
        try expect(ShiftTasks.isUsable(plan, now: now), "demo plan not usable on its own day")
        let shared = plan.assigned.filter { $0.employeeID == nil }
        try expect((9...11).contains(shared.count), "shared \(shared.count)")
        try expect(Set(shared.map { ShiftTaskGroup($0) }) == Set(ShiftTaskGroup.allCases), "groups")
        try expect(shared.filter { $0.time != nil }.count == 2, "times")
        try expect(shared.contains { $0.note != nil }, "note")
        try expect(shared.contains { $0.text.count > 100 }, "long text")
        try expect(plan.assigned.filter { $0.employeeID == bea }.count == 1, "personal")
        let overview = ShiftTasksOverview(plan: plan)
        try expect(overview.doneCount == 3, "done \(overview.doneCount)")
        try expect(Set(plan.day.compactMap(\.name)) == ["Ana R.", "Luz M."], "names")
        try expect(plan.day.allSatisfy { ($0.at ?? .distantFuture) <= now }, "done in the future")
        try expect(Set(plan.assigned.map(\.key)).count == plan.assigned.count, "duplicate keys")
        // Just after the studio's midnight: done times stay on the plan's
        // day and never after `now`.
        let justAfter = chicagoDate(2026, 3, 10, 0, 0, 30)
        let early = ShiftTasksDemo.plan(now: justAfter, coordinatorID: bea)
        try expect(ShiftTasks.isUsable(early, now: justAfter), "early demo plan not usable")
        try expect(early.day.allSatisfy { ($0.at ?? .distantFuture) <= justAfter && ShiftTasks.chicagoDay($0.at!) == early.today },
                   "early done times \(early.day.map(\.at))")
        return nil
    }

    // MARK: (n8-n12) plan day, any part, sign-off params, tick times, as of

    private static func task(_ key: String, _ when: String?, employee: UUID? = nil) -> ShiftTask {
        ShiftTask(key: key, text: "Task \(key)", note: nil, time: nil, when: when, part: nil, groupTitle: nil, employeeID: employee)
    }

    static func shiftTasksPlanDay() async throws -> String? {
        let plan = ShiftPlan(today: "2026-03-10", assigned: [task("s1", nil)], day: [], runs: [], fetchedAt: chicagoDate(2026, 3, 10, 0, 5))
        try expect(!ShiftTasks.planMatchesPunch(plan, clockIn: chicagoDate(2026, 3, 9, 23, 30)), "yesterday's punch matched today's plan")
        try expect(ShiftTasks.planMatchesPunch(plan, clockIn: chicagoDate(2026, 3, 10, 0, 0)), "punch at midnight")
        try expect(ShiftTasks.planMatchesPunch(plan, clockIn: chicagoDate(2026, 3, 10, 23, 59)), "late punch")
        // 03:00 UTC on the 11th is 22:00 on the 10th in Chicago.
        let utc = ISO8601DateFormatter().date(from: "2026-03-11T03:00:00Z")!
        try expect(ShiftTasks.planMatchesPunch(plan, clockIn: utc), "UTC day used instead of Chicago")
        try expect(!ShiftTasks.planMatchesPunch(plan, clockIn: chicagoDate(2026, 3, 11, 0, 1)), "tomorrow's punch")
        return nil
    }

    static func shiftTasksAnyPart() async throws -> String? {
        let me = UUID(), other = UUID()
        func plan(_ assigned: [ShiftTask]) -> ShiftPlan {
            ShiftPlan(today: "2026-03-10", assigned: assigned, day: [], runs: [], fetchedAt: Date())
        }
        // Only opening and closing tasks: the mid-day board is empty, the
        // card must still show so "Closing" can be picked.
        let ends = plan([task("o1", "opening"), task("c1", "closing")])
        let midDay = ShiftTasksBoard(plan: ends, punchID: UUID(), employeeID: me, opened: false, closing: false)
        try expect(midDay.rows.isEmpty, "mid-day rows \(midDay.rows.map(\.id))")
        try expect(ShiftTasks.hasTasksForAnyPart(ends, employeeID: me), "opening and closing only")
        try expect(ShiftTasks.hasTasksForAnyPart(plan([task("c1", "closing")]), employeeID: nil), "closing only")
        try expect(ShiftTasks.hasTasksForAnyPart(plan([task("p1", nil, employee: me)]), employeeID: me), "own task")
        try expect(!ShiftTasks.hasTasksForAnyPart(plan([task("p1", "closing", employee: other)]), employeeID: me), "someone else's task")
        try expect(!ShiftTasks.hasTasksForAnyPart(plan([]), employeeID: me), "empty plan")
        return nil
    }

    /// Encodes like `SupabaseAPI` (dates as `SupabaseDate`) and reads it back
    /// as a JSON object.
    private static func wireObject(_ params: ShiftSignoffParams) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(SupabaseDate.string(from: date))
        }
        let data = try encoder.encode(params)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(why: "params are not an object")
        }
        return object
    }

    static func shiftSignoffParams() async throws -> String? {
        let punch = UUID()
        let signedAt = chicagoDate(2026, 3, 10, 18, 0)

        // A stored row with both flags goes up as closing only.
        let both = ShiftSignoff(punchID: punch, opened: true, closing: true, doneKeys: ["a1"], note: nil, signedAt: signedAt)
        let bothParams = ShiftSignoffParams(signoff: both, slug: "lsp")
        try expect(!bothParams.opened && bothParams.closing, "both flags sent as \(bothParams.opened) \(bothParams.closing)")
        let opening = ShiftSignoff(punchID: punch, opened: true, closing: false, doneKeys: [], note: nil, signedAt: signedAt)
        let openingParams = ShiftSignoffParams(signoff: opening, slug: "lsp")
        try expect(openingParams.opened && !openingParams.closing, "opening")

        // No tick times: exactly the seven keys sent before, no p_done_at.
        try expect(both.doneAtData == nil && both.doneAt.isEmpty, "times on a row without any")
        let plain = try wireObject(bothParams)
        try expect(Set(plain.keys) == ["p_slug", "p_punch_id", "p_opened", "p_closing", "p_done", "p_skip_note", "p_at"],
                   "keys \(plain.keys.sorted())")
        try expect(plain["p_opened"] as? Bool == false && plain["p_closing"] as? Bool == true, "wire flags")

        // Times only for keys in p_done; UTC, fractional seconds, Z.
        let tickA = Date(timeIntervalSince1970: 1_773_165_065.125)
        let timed = ShiftSignoff(punchID: punch, opened: false, closing: false, doneKeys: ["a1", "a2"], note: nil,
                                 signedAt: signedAt, doneAt: ["a1": tickA, "zz": signedAt])
        let wire = try wireObject(ShiftSignoffParams(signoff: timed, slug: "lsp"))
        guard let doneAt = wire["p_done_at"] as? [String: String] else { throw Failure(why: "p_done_at missing") }
        try expect(Set(doneAt.keys) == ["a1"], "p_done_at keys \(doneAt.keys.sorted())")
        let stamp = doneAt["a1"] ?? ""
        try expect(stamp == "2026-03-10T17:51:05.125Z", "stamp \(stamp)")
        try expect(stamp.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#, options: .regularExpression) != nil, "format \(stamp)")
        // Times for keys not in p_done alone: argument omitted.
        let stray = ShiftSignoff(punchID: punch, opened: false, closing: false, doneKeys: ["a1"], note: nil,
                                 signedAt: signedAt, doneAt: ["zz": signedAt])
        try expect(try wireObject(ShiftSignoffParams(signoff: stray, slug: "lsp"))["p_done_at"] == nil, "p_done_at for unsent keys")

        // Survives a save and a fetch from a fresh context.
        let container = makeInMemoryContainer()
        container.mainContext.insert(timed)
        container.mainContext.insert(both)
        try container.mainContext.save()
        let fresh = ModelContext(container)
        let fetched = try fresh.fetch(FetchDescriptor<ShiftSignoff>())
        let timedID = timed.id, bothID = both.id
        guard let reread = fetched.first(where: { $0.id == timedID }),
              let rereadBoth = fetched.first(where: { $0.id == bothID }) else { throw Failure(why: "rows not fetched") }
        try expect(reread.doneAt == ["a1": tickA, "zz": signedAt], "round trip \(reread.doneAt)")
        try expect(rereadBoth.doneAt.isEmpty && rereadBoth.doneAtData == nil, "empty round trip")
        let rewire = try wireObject(ShiftSignoffParams(signoff: reread, slug: "lsp"))
        try expect((rewire["p_done_at"] as? [String: String]) == ["a1": "2026-03-10T17:51:05.125Z"], "wire after round trip")
        return nil
    }

    static func shiftTasksTickTimes() async throws -> String? {
        let punch = UUID()
        let plan = ShiftPlan(
            today: "2026-03-10",
            assigned: [task("o1", "opening"), task("s1", nil), task("s2", nil), task("c1", "closing")],
            day: [ShiftTaskDone(key: "s2", name: "Ana R.", at: chicagoDate(2026, 3, 10, 9, 0))],
            runs: [],
            fetchedAt: chicagoDate(2026, 3, 10, 9, 0)
        )
        let t1 = chicagoDate(2026, 3, 10, 14, 0), t2 = chicagoDate(2026, 3, 10, 14, 5)
        var form = ShiftTasksForm()
        form.part = .closing
        form.toggle("s1", at: t1)
        try expect(form.ticked == ["s1"] && form.tickedAt == ["s1": t1], "tick sets a time")
        form.toggle("c1", at: t2)
        form.toggle("s1", at: t2)
        try expect(form.ticked == ["c1"] && form.tickedAt == ["c1": t2], "untick clears its time \(form.tickedAt)")
        form.toggle("s1", at: t2)

        // A box already done today carries no time, even if toggled.
        form.toggle("s2", at: t2)
        let closing = ShiftTasksBoard(plan: plan, punchID: punch, opened: false, closing: true)
        let done = closing.tickedHere(form.ticked)
        try expect(Set(done) == ["s1", "c1"], "sent \(done)")
        try expect(ShiftTasks.doneTimes(form.tickedAt, done: done) == ["s1": t2, "c1": t2], "times \(ShiftTasks.doneTimes(form.tickedAt, done: done))")

        // Switching the shift choice invents nothing and drops keys that
        // are no longer sent.
        form.part = .opening
        let opening = ShiftTasksBoard(plan: plan, punchID: punch, opened: true, closing: false)
        let openingDone = opening.tickedHere(form.ticked)
        try expect(Set(openingDone) == ["s1"], "opening sent \(openingDone)")
        try expect(ShiftTasks.doneTimes(form.tickedAt, done: openingDone) == ["s1": t2], "opening times")
        try expect(ShiftTasks.doneTimes([:], done: openingDone).isEmpty, "time invented")
        return nil
    }

    static func shiftTasksAsOf() async throws -> String? {
        let now = chicagoDate(2026, 3, 10, 10, 0)
        let format: (Date) -> String = { _ in "9:41 AM" }
        let line = "3 of 10 done today"
        try expect(ShiftTasks.withFreshness(line, fetchedAt: now.addingTimeInterval(-10 * 60), now: now, formatTime: format) == line, "fresh")
        try expect(ShiftTasks.withFreshness(line, fetchedAt: now.addingTimeInterval(-15 * 60), now: now, formatTime: format) == line, "exactly 15 minutes")
        let old = ShiftTasks.withFreshness(line, fetchedAt: now.addingTimeInterval(-16 * 60), now: now, formatTime: format)
        try expect(old == "3 of 10 done today · as of 9:41 AM", old)
        try expect(!old.contains("\u{2014}") && !old.contains("\u{2013}") && !old.contains(" - "), "dash in \(old)")
        return nil
    }

    // MARK: (n13-n17) mid-shift saves

    static func shiftDraftAccumulates() async throws -> String? {
        let t1 = chicagoDate(2026, 3, 10, 10, 0), t2 = chicagoDate(2026, 3, 10, 11, 0), t3 = chicagoDate(2026, 3, 10, 12, 0)
        let first = ShiftTasks.updatedDraft(nil, saving: ShiftTicks(keys: ["s1", "o1"], times: ["s1": t1, "o1": t1]))
        try expect(first == ShiftTicks(keys: ["s1", "o1"], times: ["s1": t1, "o1": t1]), "first save \(first)")
        // Second save: s1 again (later time), s2 new, s3 new without a time.
        let second = ShiftTasks.updatedDraft(first, saving: ShiftTicks(keys: ["s1", "s2", "s3"], times: ["s1": t3, "s2": t2]))
        try expect(second.keys == ["s1", "o1", "s2", "s3"], "union \(second.keys)")
        try expect(second.times == ["s1": t1, "o1": t1, "s2": t2], "first time kept \(second.times)")
        try expect(ShiftTasks.shortName(first: " Ana ", last: "rivera") == "Ana R.", "short name")
        try expect(ShiftTasks.shortName(first: "Ana", last: "") == "Ana" && ShiftTasks.shortName(first: "", last: "R") == nil, "short name edges")
        return nil
    }

    static func shiftDraftFolds() async throws -> String? {
        let punch = UUID()
        let t1 = chicagoDate(2026, 3, 10, 10, 0), t2 = chicagoDate(2026, 3, 10, 17, 0)
        let draftTicks = ShiftTicks(keys: ["s1", "o1"], times: ["s1": t1, "o1": t1])
        let now = ShiftTicks(keys: ["c1"], times: ["c1": t2])
        let folded = ShiftTasks.foldDraft(draftTicks, intoFinal: now)
        try expect(folded.keys == ["s1", "o1", "c1"] && folded.times == ["s1": t1, "o1": t1, "c1": t2], "fold \(folded)")
        try expect(ShiftTasks.foldDraft(nil, intoFinal: now) == now, "no draft")

        // In the store: one draft, then the clock-out fold leaves one final row.
        let container = makeInMemoryContainer()
        let context = container.mainContext
        let draft = ShiftSignoff(punchID: punch, opened: false, closing: false, doneKeys: draftTicks.keys, note: nil,
                                 signedAt: t1, doneAt: draftTicks.times, isFinal: false, doneByName: "Bea C.")
        context.insert(draft)
        try context.save()
        let fromStore = ShiftTicks(keys: draft.doneKeys, times: draft.doneAt)
        let final = ShiftTasks.foldDraft(fromStore, intoFinal: now)
        context.insert(ShiftSignoff(punchID: punch, opened: false, closing: true, doneKeys: final.keys, note: nil,
                                    signedAt: t2, doneAt: final.times, doneByName: "Bea C."))
        context.delete(draft)
        try context.save()
        let rows = try ModelContext(container).fetch(FetchDescriptor<ShiftSignoff>())
        try expect(rows.count == 1 && rows[0].isFinal, "rows \(rows.count) final \(rows.map(\.isFinal))")
        try expect(rows[0].doneKeys == ["s1", "o1", "c1"] && rows[0].doneAt == ["s1": t1, "o1": t1, "c1": t2], "final row \(rows[0].doneKeys)")
        return nil
    }

    static func shiftLocalOverlay() async throws -> String? {
        let punch = UUID()
        let morning = chicagoDate(2026, 3, 10, 9, 0)
        let plan = ShiftPlan(
            today: "2026-03-10",
            assigned: [task("o1", "opening"), task("s1", nil), task("s2", nil), task("c1", "closing")],
            day: [ShiftTaskDone(key: "o1", name: "Ana R.", at: morning)],
            runs: [],
            fetchedAt: morning
        )
        let t1 = chicagoDate(2026, 3, 10, 11, 0), t2 = chicagoDate(2026, 3, 10, 12, 0)
        let local = [
            ShiftLocalTicks(punchID: punch, name: "Bea C.", keys: ["s1", "o1", "zz"], times: ["s1": t2], savedAt: t2),
            ShiftLocalTicks(punchID: punch, name: "Bea C.", keys: ["s1", "s2"], times: ["s1": t1], savedAt: t2),
            // Yesterday's row never counts.
            ShiftLocalTicks(punchID: punch, name: "Old R.", keys: ["c1"], times: [:], savedAt: chicagoDate(2026, 3, 9, 20, 0)),
        ]
        let overlaid = ShiftTasks.overlay(plan, local: local)
        let overview = ShiftTasksOverview(plan: overlaid)
        let done = Dictionary(uniqueKeysWithValues: overview.rows.compactMap { row in row.done.map { (row.id, $0) } })
        try expect(done["o1"] == ShiftTaskDone(key: "o1", name: "Ana R.", at: morning), "server entry lost \(String(describing: done["o1"]))")
        try expect(done["s1"] == ShiftTaskDone(key: "s1", name: "Bea C.", at: t1), "earliest local tick \(String(describing: done["s1"]))")
        try expect(done["s2"] == ShiftTaskDone(key: "s2", name: "Bea C.", at: t2), "save time used \(String(describing: done["s2"]))")
        try expect(done["c1"] == nil, "yesterday's row counted")
        try expect(overview.total == 4 && overview.doneCount == 3, "counts \(overview.doneCount) of \(overview.total)")
        try expect(overlaid.day.filter { $0.key == "o1" }.count == 1, "duplicate day entry")
        try expect(ShiftTasksCard.doneLabel(done["s1"]!).hasPrefix("Done, Bea C. "), ShiftTasksCard.doneLabel(done["s1"]!))
        // Every key done locally still caps at the total.
        let all = ShiftTasks.overlay(plan, local: [ShiftLocalTicks(punchID: punch, name: nil, keys: ["o1", "s1", "s2", "c1", "s1"], times: [:], savedAt: t2)])
        let capped = ShiftTasksOverview(plan: all)
        try expect(capped.doneCount == capped.total && capped.total == 4, "capped \(capped.doneCount) of \(capped.total)")
        // The clock-out board sees saved ticks as done (read only).
        let board = ShiftTasksBoard(plan: overlaid, punchID: punch, opened: true, closing: false)
        try expect(board.tickedHere(["s1", "s2", "c1"]).isEmpty, "saved ticks sendable again \(board.tickedHere(["s1", "s2", "c1"]))")
        try expect(ShiftTasks.overlay(plan, local: []) == plan, "empty overlay changed the plan")
        return nil
    }

    static func shiftDraftParams() async throws -> String? {
        let punch = UUID()
        let t1 = chicagoDate(2026, 3, 10, 11, 0), t2 = chicagoDate(2026, 3, 10, 12, 0)
        let final = ShiftSignoff(punchID: punch, opened: true, closing: false, doneKeys: ["s1"], note: "Ran out of towels", signedAt: t2)
        let finalWire = try wireObject(ShiftSignoffParams(signoff: final, slug: "lsp"))
        try expect(Set(finalWire.keys) == ["p_slug", "p_punch_id", "p_opened", "p_closing", "p_done", "p_skip_note", "p_at"],
                   "final keys \(finalWire.keys.sorted())")
        try expect(finalWire["p_opened"] as? Bool == true && finalWire["p_skip_note"] as? String == "Ran out of towels", "final values")

        // A draft that somehow holds a part and a note still goes as a
        // plain save.
        let draft = ShiftSignoff(punchID: punch, opened: true, closing: true, doneKeys: ["s1", "s2"], note: "x",
                                 signedAt: t2, doneAt: ["s1": t1], isFinal: false)
        let draftWire = try wireObject(ShiftSignoffParams(signoff: draft, slug: "lsp"))
        try expect(draftWire["p_submit"] as? Bool == false, "p_submit \(String(describing: draftWire["p_submit"]))")
        try expect(draftWire["p_opened"] as? Bool == false && draftWire["p_closing"] as? Bool == false, "draft parts")
        try expect(draftWire["p_skip_note"] is NSNull, "draft note \(String(describing: draftWire["p_skip_note"]))")
        try expect((draftWire["p_done"] as? [String]) == ["s1", "s2"], "draft done")
        try expect((draftWire["p_done_at"] as? [String: String]) == ["s1": SupabaseDate.string(from: t1)], "draft done_at")
        try expect(draftWire["p_at"] as? String == SupabaseDate.string(from: t2), "draft at")
        return nil
    }

    static func shiftDraftNotPushed() async throws -> String? {
        let h = Harness()
        defer { h.cleanup() }
        h.server.script("POST", SupabaseRPC.shiftPlan, status: 404)
        let punch = UUID()
        let draft = ShiftSignoff(punchID: punch, opened: false, closing: false, doneKeys: ["s1"], note: nil,
                                 signedAt: chicagoDate(2026, 3, 10, 11, 0), isFinal: false)
        h.context.insert(draft)
        try h.context.save()
        func signoffPosts() -> Int {
            h.server.requests.filter { $0.method == "POST" && $0.table == SupabaseRPC.shiftSignoff }.count
        }

        // Ship state: the draft is never sent and stays queued.
        try expect(!SupabaseConfig.midShiftSaveIsLive, "mid-shift save switched on before the server has it")
        await h.engine.syncNow()
        try expect(signoffPosts() == 0, "draft sent with the flag off (\(signoffPosts()))")
        try expect(draft.needsSync && draft.rejectedReason == nil && !draft.isDeleted, "draft changed")
        await h.engine.pushShiftSignoffs(sendDrafts: false)
        try expect(signoffPosts() == 0, "draft sent on a direct push")

        // A final row next to it is still sent, and only it.
        h.server.script("POST", SupabaseRPC.shiftSignoff, status: 404)
        let final = ShiftSignoff(punchID: punch, opened: false, closing: true, doneKeys: ["s1"], note: nil,
                                 signedAt: chicagoDate(2026, 3, 10, 18, 0))
        h.context.insert(final)
        try h.context.save()
        await h.engine.pushShiftSignoffs(sendDrafts: false)
        try expect(signoffPosts() == 1, "final sign-off posts \(signoffPosts())")

        // Flag on: the draft (earlier) goes first.
        h.server.script("POST", SupabaseRPC.shiftSignoff, status: 404)
        await h.engine.pushShiftSignoffs(sendDrafts: true)
        try expect(signoffPosts() == 2, "draft not sent with the flag on (\(signoffPosts()))")
        try expect(draft.needsSync && !draft.isFinal, "draft after a 404")
        return nil
    }
}
#endif
