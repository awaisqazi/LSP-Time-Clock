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
        let schema = Schema([Employee.self, PunchLog.self, PendingDeletion.self, KioskMessage.self, MessageReceipt.self])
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
}
#endif
