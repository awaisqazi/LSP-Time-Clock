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
    private var rpcAnswers: [(function: String, status: Int, body: String)] = []
    private var _rpcCalls: [(function: String, params: [String: Any])] = []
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
    /// The next call to `function` answers `body` with `status`, and its
    /// parameters are kept in `rpcCalls`.
    func answerRPC(_ function: String, status: Int = 200, body: String) {
        locked { rpcAnswers.append((function, status, body)) }
    }
    var rpcCalls: [(function: String, params: [String: Any])] { locked { _rpcCalls } }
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

        if method == "POST", let i = rpcAnswers.firstIndex(where: { $0.function == table }) {
            let entry = rpcAnswers.remove(at: i)
            let params = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            _rpcCalls.append((table, params))
            log(method, table, query, entry.status, 0)
            return respond(url: url, entry.status, entry.body)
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
        await run("n16-shift-tick-params", shiftTickParams)
        await run("n17-shift-tick-missing-keeps-draft", shiftTickMissing)
        await run("n18-shift-plan-run-ticks-decode", shiftPlanRunTicks)
        await run("n19-shift-draft-undo-and-retick", shiftDraftUndo)
        await run("n20-shift-fold-minus-undone", shiftFoldMinusUndone)
        await run("n21-shift-overlay-undo", shiftOverlayUndo)
        await run("n22-shift-apply-tick", shiftApplyTick)
        await run("n23-shift-tick-accepted-and-undo-only", shiftTickAccepted)
        await run("n24-shift-tick-rejected-and-retry", shiftTickRejected)
        await run("st1-shift-admin-decode", stDecode)
        await run("st2-shift-admin-applies-on", stAppliesOn)
        await run("st3-shift-admin-week-helpers", stWeekHelpers)
        await run("st4-shift-admin-wording", stWording)
        await run("st5-shift-admin-form", stForm)
        await run("st6-shift-admin-planner-table", stPlannerTable)
        await run("st7-shift-admin-planner-all-none-mixed-group", stPlannerTicks)
        await run("st8-shift-admin-live-request-shapes", stLiveRequests)
        await run("st9-shift-admin-live-failures", stLiveFailures)
        await run("st10-shift-admin-stand-in-rules", stStandInRules)
        await run("st11-shift-admin-model-add-edit-override", stModelAddEdit)
        await run("st12-shift-admin-model-remove-and-bring-back", stModelRemove)
        await run("st13-shift-admin-model-changed-reopens-editor", stModelChanged)
        await run("st14-shift-admin-model-dropped-connection", stModelDropped)
        await run("st15-shift-admin-model-partial-all", stModelPartial)
        await run("st16-shift-admin-model-badge-step", stModelBadge)
        await run("st17-shift-admin-model-past-day", stModelPastDay)
        await run("st18-shift-admin-model-cannot-edit-states", stModelStates)
        await run("st19-shift-admin-model-remove-precheck", stModelRemoveCheck)
        await run("st20-shift-admin-model-waiting-ticks", stModelTicks)
        await run("st21-shift-admin-demo-content", stDemoContent)
        await run("st22-shift-admin-writes-sent-once", stWritesSentOnce)
        await run("st23-shift-admin-discard-moves", stModelDiscardMoves)
        await run("st24-shift-admin-not-switched-on-stays", stModelNotSwitchedOnStays)
        await run("st25-shift-admin-history-not-on-timer", stModelHistoryReads)
        await run("st26-shift-admin-read-waits-for-sheet", stModelReadWaitsForSheet)
        await run("st27-shift-admin-repeat-scan-ignored", stModelRepeatScan)
        await run("st28-shift-admin-char-length", stCharLength)
        await run("st29-shift-admin-leave-asks", stModelLeaveAsks)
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
    private static func wireObject<P: Encodable>(_ params: P) throws -> [String: Any] {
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

    static func shiftTickParams() async throws -> String? {
        let punch = UUID(uuidString: "A1B2C3D4-0000-4000-8000-ABCDEF012345")!
        let t1 = chicagoDate(2026, 3, 10, 11, 0), t2 = chicagoDate(2026, 3, 10, 12, 0)

        // Done and undone kept apart (a key in both is sent as done);
        // p_done_at only for keys in p_done.
        let both = ShiftTickParams(slug: "lsp", punchID: punch, done: ["a", "b"], undone: ["b", "c"], at: t2,
                                   doneAt: ["a": t1, "c": t1, "z": t1])
        let wire = try wireObject(both)
        try expect(Set(wire.keys) == ["p_slug", "p_punch_id", "p_done", "p_undone", "p_at", "p_done_at"], "keys \(wire.keys.sorted())")
        try expect(wire["p_punch_id"] as? String == "a1b2c3d4-0000-4000-8000-abcdef012345", "punch id")
        try expect((wire["p_done"] as? [String]) == ["a", "b"] && (wire["p_undone"] as? [String]) == ["c"], "done / undone")
        try expect((wire["p_done_at"] as? [String: String]) == ["a": SupabaseDate.string(from: t1)], "done_at \(String(describing: wire["p_done_at"]))")
        try expect(wire["p_at"] as? String == SupabaseDate.string(from: t2), "at")

        // Nothing undone: p_undone left out; nothing done: p_done empty,
        // no p_done_at.
        let plain = try wireObject(ShiftTickParams(slug: "lsp", punchID: punch, done: ["a"], undone: [], at: t2))
        try expect(Set(plain.keys) == ["p_slug", "p_punch_id", "p_done", "p_at"], "plain keys \(plain.keys.sorted())")
        let undoOnly = try wireObject(ShiftTickParams(slug: "lsp", punchID: punch, done: [], undone: ["a"], at: t2, doneAt: ["a": t1]))
        try expect((undoOnly["p_done"] as? [String]) == [] && undoOnly["p_done_at"] == nil && (undoOnly["p_undone"] as? [String]) == ["a"],
                   "undo only \(undoOnly)")

        // From a stored draft.
        let draft = ShiftSignoff(punchID: punch, opened: true, closing: true, doneKeys: ["s1"], note: "x",
                                 signedAt: t2, doneAt: ["s1": t1], isFinal: false, undoneKeys: ["o1"])
        let fromDraft = try wireObject(ShiftTickParams(signoff: draft, slug: "lsp"))
        try expect((fromDraft["p_done"] as? [String]) == ["s1"] && (fromDraft["p_undone"] as? [String]) == ["o1"], "draft params")
        try expect(fromDraft["p_opened"] == nil && fromDraft["p_skip_note"] == nil && fromDraft["p_submit"] == nil, "draft carries sign-off keys")

        // The sign-off request is what it always was: seven keys, no p_submit.
        let final = ShiftSignoff(punchID: punch, opened: true, closing: false, doneKeys: ["s1"], note: "Ran out of towels", signedAt: t2)
        let finalWire = try wireObject(ShiftSignoffParams(signoff: final, slug: "lsp"))
        try expect(Set(finalWire.keys) == ["p_slug", "p_punch_id", "p_opened", "p_closing", "p_done", "p_skip_note", "p_at"],
                   "final keys \(finalWire.keys.sorted())")
        return nil
    }

    /// A harness signed in and idle, with no plan.
    private static func signedInHarness() async -> Harness {
        let h = Harness()
        h.server.script("POST", SupabaseRPC.shiftPlan, status: 404)
        await h.engine.syncNow()
        h.server.resetLog()
        return h
    }

    private static func posts(_ h: Harness, _ function: String) -> Int {
        h.server.requests.filter { $0.method == "POST" && $0.table == function }.count
    }

    private static let tickOK = #"{"ok":true,"run_id":"11111111-2222-4333-8444-555555555555","submitted":false,"ticks":{"s3":"2026-03-10T16:00:00.000Z"},"kiosk_ticked":["s3"]}"#
    private static let signoffOK = #"{"ok":true,"run_id":"11111111-2222-4333-8444-555555555555","assigned_count":3,"assigned_done":2,"already":false}"#

    static func shiftTickMissing() async throws -> String? {
        let h = await signedInHarness()
        defer { h.cleanup() }
        let t0 = chicagoDate(2026, 3, 10, 12, 0)
        let draft = ShiftSignoff(punchID: UUID(), opened: false, closing: false, doneKeys: ["s1"], note: nil,
                                 signedAt: chicagoDate(2026, 3, 10, 10, 0), isFinal: false)
        let other = ShiftSignoff(punchID: UUID(), opened: false, closing: true, doneKeys: ["c1"], note: nil,
                                 signedAt: chicagoDate(2026, 3, 10, 11, 0))
        h.context.insert(draft)
        h.context.insert(other)
        try h.context.save()

        // Function not found: the draft waits, the other punch's final goes.
        h.server.script("POST", SupabaseRPC.shiftTick, status: 404)
        h.server.answerRPC(SupabaseRPC.shiftSignoff, body: signoffOK)
        await h.engine.pushShiftSignoffs(now: t0)
        try expect(posts(h, SupabaseRPC.shiftTick) == 1 && posts(h, SupabaseRPC.shiftSignoff) == 1,
                   "posts tick \(posts(h, SupabaseRPC.shiftTick)) signoff \(posts(h, SupabaseRPC.shiftSignoff))")
        try expect(draft.needsSync && draft.rejectedReason == nil && !draft.isDeleted, "draft dropped after a 404")
        try expect(!other.needsSync && other.rejectedReason == nil, "final row of another punch not sent")

        // Inside the back-off: not tried again.
        await h.engine.pushShiftSignoffs(now: t0.addingTimeInterval(60))
        try expect(posts(h, SupabaseRPC.shiftTick) == 1, "tick retried inside the back-off")

        // After it: tried, and accepted.
        h.server.answerRPC(SupabaseRPC.shiftTick, body: tickOK)
        await h.engine.pushShiftSignoffs(now: t0.addingTimeInterval(SyncEngine.shiftTickRetryInterval + 1))
        try expect(posts(h, SupabaseRPC.shiftTick) == 2 && !draft.needsSync && !draft.isDeleted, "draft after the back-off")
        return nil
    }

    static func shiftPlanRunTicks() async throws -> String? {
        let punch = "a1b2c3d4-0000-4000-8000-abcdef012345"
        let withTicks = Data(#"""
        {"ok":true,"today":"2026-03-10","assigned":[],"day":[],
         "runs":[{"punch_id":"\#(punch)","parts":[],"ticked":["S1"],"submitted_at":null,
                  "ticks":{"S1":"2026-03-10T16:00:00.000Z","bad":"nope"},"kiosk_ticked":["S1"]}]}
        """#.utf8)
        guard let plan = ShiftTasks.decodePlan(withTicks), let run = plan.runs.first else { throw Failure(why: "plan with ticks") }
        try expect(run.ticked == ["s1"] && run.kioskTicked == ["s1"], "keys \(run.ticked) \(run.kioskTicked)")
        try expect(run.ticks == ["s1": SupabaseDate.parse("2026-03-10T16:00:00.000Z")!], "ticks \(run.ticks)")

        let older = Data(#"""
        {"ok":true,"today":"2026-03-10","assigned":[],"day":[],
         "runs":[{"punch_id":"\#(punch)","parts":["opening"],"ticked":["s1"],"submitted_at":null}]}
        """#.utf8)
        guard let oldPlan = ShiftTasks.decodePlan(older), let oldRun = oldPlan.runs.first else { throw Failure(why: "older answer") }
        try expect(oldRun.ticks.isEmpty && oldRun.kioskTicked.isEmpty && oldRun.ticked == ["s1"], "older answer run")

        // A cache file written before these fields existed still loads.
        var cached = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as! [String: Any]
        var runs = cached["runs"] as! [[String: Any]]
        runs[0].removeValue(forKey: "ticks")
        runs[0].removeValue(forKey: "kioskTicked")
        cached["runs"] = runs
        let url = FileManager.default.temporaryDirectory.appending(path: "selftest-plan-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONSerialization.data(withJSONObject: cached).write(to: url)
        let store = ShiftPlanStore(url: url)
        guard let loaded = store.plan else { throw Failure(why: "old cache file did not load") }
        try expect(loaded.runs.first?.ticked == ["s1"] && loaded.runs.first?.ticks == [:] && loaded.runs.first?.kioskTicked == [],
                   "old cache run \(String(describing: loaded.runs.first))")
        // And the current format round-trips.
        try expect(try JSONDecoder().decode(ShiftPlan.self, from: JSONEncoder().encode(plan)) == plan, "round trip")
        return nil
    }

    static func shiftDraftUndo() async throws -> String? {
        let t1 = chicagoDate(2026, 3, 10, 10, 0), t2 = chicagoDate(2026, 3, 10, 11, 0), t3 = chicagoDate(2026, 3, 10, 12, 0)
        let first = ShiftTasks.updatedDraft(nil, saving: ShiftTicks(keys: ["s1", "s2"], times: ["s1": t1, "s2": t1]))
        // Take s1 back.
        let second = ShiftTasks.updatedDraft(first, saving: ShiftTicks(keys: [], times: [:], undone: ["s1"]))
        try expect(second == ShiftTicks(keys: ["s2"], times: ["s2": t1], undone: ["s1"]), "undo \(second)")
        // Tick s1 again, and s3: the pending undo clears, s1 has its new time.
        let third = ShiftTasks.updatedDraft(second, saving: ShiftTicks(keys: ["s1", "s3"], times: ["s1": t3, "s3": t2]))
        try expect(third == ShiftTicks(keys: ["s2", "s1", "s3"], times: ["s2": t1, "s1": t3, "s3": t2], undone: []), "re-tick \(third)")
        // An undo with no draft (the tick came from the server's kiosk_ticked).
        let fresh = ShiftTasks.updatedDraft(nil, saving: ShiftTicks(keys: [], times: [:], undone: ["o1"]))
        try expect(fresh == ShiftTicks(keys: [], times: [:], undone: ["o1"]), "undo without a draft \(fresh)")
        for ticks in [first, second, third, fresh] {
            try expect(Set(ticks.keys).isDisjoint(with: ticks.undone), "done and undone share a key in \(ticks)")
        }
        return nil
    }

    static func shiftFoldMinusUndone() async throws -> String? {
        let t1 = chicagoDate(2026, 3, 10, 10, 0), t2 = chicagoDate(2026, 3, 10, 17, 0)
        let draft = ShiftTicks(keys: ["s1", "s2"], times: ["s1": t1, "s2": t1], undone: ["o1"])
        let now = ShiftTicks(keys: ["c1"], times: ["c1": t2], undone: ["s2"])
        let folded = ShiftTasks.foldDraft(draft, intoFinal: now)
        try expect(folded.keys == ["s1", "c1"] && folded.times == ["s1": t1, "c1": t2], "final keys \(folded)")
        try expect(folded.undone == ["o1", "s2"], "still to take back \(folded.undone)")
        // Taken back earlier, ticked again at clock-out: sent as done.
        let again = ShiftTasks.foldDraft(draft, intoFinal: ShiftTicks(keys: ["o1"], times: ["o1": t2]))
        try expect(again.keys.contains("o1") && again.undone.isEmpty, "re-ticked at clock-out \(again)")
        // The undo-only row the screen writes.
        let undoOnly = ShiftSignoff(punchID: UUID(), opened: false, closing: false, doneKeys: [], note: nil,
                                    signedAt: t2.addingTimeInterval(-0.001), isFinal: false, undoneKeys: folded.undone)
        try expect(undoOnly.isUndoOnly && undoOnly.localTicks.undone == ["o1", "s2"], "undo-only row")
        let final = ShiftSignoff(punchID: UUID(), opened: false, closing: false, doneKeys: [], note: nil, signedAt: t2, undoneKeys: ["x"])
        try expect(!final.isUndoOnly && final.localTicks.undone.isEmpty, "final row treated as an undo")
        return nil
    }

    static func shiftOverlayUndo() async throws -> String? {
        let punch = UUID(), other = UUID()
        let t1 = chicagoDate(2026, 3, 10, 9, 0), t2 = chicagoDate(2026, 3, 10, 9, 30), t3 = chicagoDate(2026, 3, 10, 10, 0)
        let plan = ShiftPlan(
            today: "2026-03-10",
            assigned: [task("s1", nil), task("s2", nil), task("o1", nil), task("c1", nil), task("x1", nil)],
            day: [ShiftTaskDone(key: "s1", name: "Bea C.", at: t1),
                  ShiftTaskDone(key: "s2", name: "Ana R.", at: t2),
                  ShiftTaskDone(key: "o1", name: "Bea C.", at: t3),
                  ShiftTaskDone(key: "x1", name: "Bea C.", at: t3)],
            runs: [ShiftTaskRun(punchID: punch, parts: [], ticked: ["s1", "x1"], submittedAt: nil,
                                ticks: ["s1": t1, "x1": t1], kioskTicked: ["s1", "x1"]),
                   ShiftTaskRun(punchID: other, parts: [], ticked: ["s2"], submittedAt: nil, ticks: ["s2": t2], kioskTicked: [])],
            fetchedAt: t1
        )
        let local = [ShiftLocalTicks(punchID: punch, name: "Bea C.", keys: ["c1"], times: [:], savedAt: t3,
                                     undone: ["s1", "s2", "o1", "x1"])]
        let overlaid = ShiftTasks.overlay(plan, local: local)
        let dayKeys = Set(overlaid.day.map(\.key))
        // s1: own tick (time matches). o1: no run time, same name. Both go.
        try expect(!dayKeys.contains("s1") && !dayKeys.contains("o1"), "own ticks kept \(dayKeys.sorted())")
        // s2: Ana's entry stays. x1: the run's time differs from the day entry, so it is not ours to drop.
        try expect(dayKeys.contains("s2") && dayKeys.contains("x1"), "someone else's entry removed \(dayKeys.sorted())")
        try expect(dayKeys.contains("c1"), "local tick not laid on")
        let run = overlaid.run(for: punch)
        try expect(run?.ticked == [] && run?.kioskTicked == [] && run?.ticks == [:], "run \(String(describing: run))")
        try expect(overlaid.run(for: other) == plan.run(for: other), "another punch's run changed")
        // A key undone and done in local rows of one punch ends undone here.
        let mixed = ShiftTasks.overlay(plan, local: local + [ShiftLocalTicks(punchID: punch, name: "Bea C.", keys: ["o1"], times: [:], savedAt: t1)])
        try expect(!mixed.day.contains { $0.key == "o1" }, "undone key laid on again")

        // The board: c1 (local draft) is mine to untick; s2 (Ana) is not.
        let board = ShiftTasksBoard(plan: overlaid, punchID: punch, opened: false, closing: false, draftKeys: ["c1"])
        try expect(board.rows.first { $0.id == "c1" }?.mine == true, "draft tick not mine")
        try expect(board.rows.first { $0.id == "s2" }?.mine == false, "someone else's tick mine")
        try expect(board.rows.first { $0.id == "s1" }?.done == nil, "undone key still done")
        try expect(board.untickedHere(["c1", "s2"]) == ["c1"], "untickedHere \(board.untickedHere(["c1", "s2"]))")
        try expect(board.doneCount(ticked: [], unticked: ["c1"]) == board.doneCount(ticked: []) - 1, "unticked row counted done")
        // Signed off: nothing is mine.
        var signed = overlaid
        signed.runs[0].submittedAt = t3
        signed.runs[0].kioskTicked = ["x1"]
        let signedBoard = ShiftTasksBoard(plan: signed, punchID: punch, opened: false, closing: false, draftKeys: ["c1"])
        try expect(!signedBoard.rows.contains { $0.mine }, "mine on a signed-off run")
        // Phone tick (in ticked, not kioskTicked) is not mine.
        let phone = ShiftTasksBoard(plan: plan, punchID: other, opened: false, closing: false)
        try expect(phone.rows.first { $0.id == "s2" }?.mine == false, "phone tick mine")
        return nil
    }

    static func shiftApplyTick() async throws -> String? {
        let punch = UUID()
        let t1 = chicagoDate(2026, 3, 10, 9, 0), t2 = chicagoDate(2026, 3, 10, 10, 0), saved = chicagoDate(2026, 3, 10, 10, 5)
        let plan = ShiftPlan(
            today: "2026-03-10",
            assigned: [task("s1", nil), task("c1", nil), task("s2", nil)],
            day: [ShiftTaskDone(key: "s1", name: "Bea C.", at: t1), ShiftTaskDone(key: "s2", name: "Ana R.", at: t1)],
            runs: [],
            fetchedAt: t1
        )
        let answer = ShiftTickResult(runID: UUID(), submitted: false, ticks: ["c1": t2], kioskTicked: ["c1"])
        let applied = ShiftTasks.applyTick(plan, punchID: punch, answer: answer, undone: ["s1", "s2"], name: "Bea C.", savedAt: saved)
        guard let run = applied.run(for: punch) else { throw Failure(why: "run not added") }
        try expect(run.parts == [] && run.ticked == ["c1"] && run.ticks == ["c1": t2] && run.kioskTicked == ["c1"] && run.submittedAt == nil,
                   "run \(run)")
        try expect(!applied.day.contains { $0.key == "s1" } && applied.day.contains { $0.key == "s2" }, "day \(applied.day.map(\.key))")
        // The run is replaced, not duplicated; submitted stamps the save time.
        let signed = ShiftTasks.applyTick(applied, punchID: punch,
                                          answer: ShiftTickResult(runID: UUID(), submitted: true, ticks: ["c1": t2, "s1": t2], kioskTicked: ["c1"]),
                                          undone: [], name: "Bea C.", savedAt: saved)
        try expect(signed.runs.count == 1 && signed.runs[0].submittedAt == saved && signed.runs[0].ticked == ["c1", "s1"], "signed \(signed.runs)")
        // No run on the server: the plan is left alone.
        try expect(ShiftTasks.applyTick(plan, punchID: punch, answer: ShiftTickResult(runID: nil, submitted: false, ticks: [:], kioskTicked: []),
                                        undone: ["s1"], name: "Bea C.", savedAt: saved) == plan, "null run_id changed the plan")

        // Reading the answer.
        guard case .accepted(let read) = ShiftTasks.tickOutcome(Data(tickOK.utf8)) else { throw Failure(why: "ok answer") }
        try expect(read.runID != nil && !read.submitted && read.kioskTicked == ["s3"] && read.ticks.keys.sorted() == ["s3"], "read \(read)")
        try expect(ShiftTasks.tickOutcome(Data(#"{"ok":false,"reason":"bad-punch"}"#.utf8)) == .rejected("bad-punch"), "bad-punch")
        try expect(ShiftTasks.tickOutcome(Data(#"{"ok":false,"reason":"bad-done"}"#.utf8)) == .rejected("bad-done"), "bad-done")
        try expect(ShiftTasks.tickOutcome(Data(#"{"ok":false,"reason":"forbidden"}"#.utf8)) == .retryLater, "forbidden")
        try expect(ShiftTasks.tickOutcome(Data("junk".utf8)) == .retryLater, "junk")
        return nil
    }

    static func shiftTickAccepted() async throws -> String? {
        let h = await signedInHarness()
        defer { h.cleanup() }
        let q = UUID(), p = UUID()
        let t0 = chicagoDate(2026, 3, 10, 10, 0), t2 = chicagoDate(2026, 3, 10, 17, 0)
        h.engine.shiftPlan = ShiftPlan(today: "2026-03-10", assigned: [task("s3", nil)], day: [], runs: [], fetchedAt: t0)
        let draft = ShiftSignoff(punchID: q, opened: false, closing: false, doneKeys: ["s3"], note: nil,
                                 signedAt: t0, doneAt: ["s3": t0], isFinal: false, doneByName: "Bea C.", undoneKeys: ["s4"])
        // Clock-out on punch p with a tick taken back: the final row and
        // its undo-only row, a millisecond earlier.
        let final = ShiftSignoff(punchID: p, opened: false, closing: true, doneKeys: ["c1"], note: nil, signedAt: t2)
        let undoOnly = ShiftSignoff(punchID: p, opened: false, closing: false, doneKeys: [], note: nil,
                                    signedAt: t2.addingTimeInterval(-0.001), isFinal: false, undoneKeys: ["s1"])
        for row in [final, undoOnly, draft] { h.context.insert(row) }
        try h.context.save()
        h.server.answerRPC(SupabaseRPC.shiftTick, body: tickOK)
        h.server.answerRPC(SupabaseRPC.shiftTick, body: #"{"ok":true,"run_id":"11111111-2222-4333-8444-555555555556","submitted":false,"ticks":{},"kiosk_ticked":[]}"#)
        h.server.answerRPC(SupabaseRPC.shiftSignoff, body: signoffOK)
        await h.engine.pushShiftSignoffs(now: t2)

        let calls = h.server.rpcCalls
        try expect(calls.map(\.function) == [SupabaseRPC.shiftTick, SupabaseRPC.shiftTick, SupabaseRPC.shiftSignoff], "order \(calls.map(\.function))")
        try expect((calls[0].params["p_undone"] as? [String]) == ["s4"] && (calls[0].params["p_done"] as? [String]) == ["s3"], "draft call \(calls[0].params)")
        try expect((calls[1].params["p_undone"] as? [String]) == ["s1"] && (calls[1].params["p_done"] as? [String]) == [], "undo call \(calls[1].params)")
        try expect(calls[1].params["p_punch_id"] as? String == p.uuidString.lowercased(), "undo punch")
        try expect(calls[2].params["p_submit"] == nil && calls[2].params["p_punch_id"] as? String == p.uuidString.lowercased(), "final call")

        try expect(!draft.isDeleted && !draft.needsSync && draft.undoneKeys.isEmpty && draft.rejectedReason == nil, "accepted draft")
        try expect(undoOnly.isDeleted || undoOnly.modelContext == nil, "undo-only row kept after its sign-off")
        try expect(!final.needsSync, "final not sent")
        let run = h.engine.shiftPlan?.run(for: q)
        try expect(run?.kioskTicked == ["s3"] && run?.ticked == ["s3"], "plan not updated \(String(describing: run))")
        return nil
    }

    static func shiftTickRejected() async throws -> String? {
        let h = await signedInHarness()
        defer { h.cleanup() }
        let t0 = chicagoDate(2026, 3, 10, 10, 0), t2 = chicagoDate(2026, 3, 10, 17, 0)
        let draft = ShiftSignoff(punchID: UUID(), opened: false, closing: false, doneKeys: ["s3"], note: nil,
                                 signedAt: t0, isFinal: false)
        h.context.insert(draft)
        try h.context.save()
        h.server.answerRPC(SupabaseRPC.shiftTick, body: #"{"ok":false,"reason":"bad-punch"}"#)
        await h.engine.pushShiftSignoffs(now: t0)
        try expect(!draft.needsSync && draft.rejectedReason == "bad-punch" && !draft.isDeleted, "bad-punch draft")

        // Retry later on an undo-only row: it and its final row both wait.
        let p = UUID()
        let final = ShiftSignoff(punchID: p, opened: false, closing: true, doneKeys: ["c1"], note: nil, signedAt: t2)
        let undoOnly = ShiftSignoff(punchID: p, opened: false, closing: false, doneKeys: [], note: nil,
                                    signedAt: t2.addingTimeInterval(-0.001), isFinal: false, undoneKeys: ["s1"])
        h.context.insert(final)
        h.context.insert(undoOnly)
        try h.context.save()
        h.server.answerRPC(SupabaseRPC.shiftTick, body: #"{"ok":false,"reason":"forbidden"}"#)
        await h.engine.pushShiftSignoffs(now: t2)
        try expect(undoOnly.needsSync && !undoOnly.isDeleted && final.needsSync, "retry later")
        try expect(posts(h, SupabaseRPC.shiftSignoff) == 0, "final sent before its undo")

        // Tick function missing: the undo-only row goes, the final follows
        // in the same run.
        h.server.script("POST", SupabaseRPC.shiftTick, status: 404)
        h.server.answerRPC(SupabaseRPC.shiftSignoff, body: signoffOK)
        await h.engine.pushShiftSignoffs(now: t2.addingTimeInterval(60))
        try expect((undoOnly.isDeleted || undoOnly.modelContext == nil) && !final.needsSync, "404 on undo-only")
        return nil
    }
}

// MARK: - (st) Shift Tasks editor in the admin area
//
// Pure rules, the live backend's requests against the fake server, and the
// screen model against the in-memory stand-in. Nothing here reaches the
// network. "Today" is Monday 2026-12-07 at noon in the studio's time zone.

/// A backend whose every call fails the same way.
final class ShiftAdminFailingBackend: ShiftTaskAdminBackend {
    let slug = "studio"
    let error: ShiftAdminError
    init(_ error: ShiftAdminError) { self.error = error }
    func list(from: String, to: String) async throws -> ShiftAssignList { throw error }
    func library() async throws -> [ShiftLibraryGroup] { throw error }
    func history(limit: Int, before: Int64?) async throws -> [ShiftHistoryEntry] { throw error }
    func checkEditor(badge: String) async throws -> ShiftEditorIdentity { throw error }
    func save(_ assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? { throw error }
    func delete(id: String, badge: String) async throws { throw error }
    func skip(id: String, date: String, skip: Bool, badge: String) async throws -> ShiftAssignment? { throw error }
    func override(id: String, date: String, assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? { throw error }
}

/// A transport that answers only after five seconds, for the time limit.
nonisolated final class ShiftAdminSlowTransport: SyncTransport, @unchecked Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await Task.sleep(for: .seconds(5))
        let url = request.url ?? URL(string: "https://fake.invalid")!
        return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

extension SyncSelfTest {

    private static let stToday = "2026-12-07"
    private static var stNow: Date { ShiftAdmin.noon(of: stToday) ?? Date() }
    private static let stStamp = "2026-12-06T15:12:00.123456+00:00"

    private final class STCounter { var count = 0 }

    /// The model on the demo stand-in, loaded, with its timer stopped.
    private static func stModel(mode: ShiftTaskAdminDemo.Mode = .basic, cached: ShiftPlan? = nil,
                                prepare: (ShiftTaskAdminStandIn) -> Void = { _ in })
        async -> (model: ShiftTaskAdminModel, standIn: ShiftTaskAdminStandIn, kiosk: STCounter) {
        let now = { stNow }
        let standIn = ShiftTaskAdminDemo.makeStandIn(mode: mode, now: now)
        prepare(standIn)
        let kiosk = STCounter()
        let model = ShiftTaskAdminModel(backend: standIn, refreshKioskPlan: { kiosk.count += 1 },
                                        cachedPlan: { cached }, now: now)
        await model.start()
        model.stop()
        return (model, standIn, kiosk)
    }

    private static func stError(_ body: () async throws -> Void) async -> ShiftAdminError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? ShiftAdminError ?? .unexpected(status: -1)
        }
    }

    /// Review, answer, Save change, and scan `tag`.
    private static func stConfirm(_ model: ShiftTaskAdminModel, _ choice: ShiftApplyChoice? = nil,
                                  tag: String = "0019990101") async throws {
        try expect(model.confirmation != nil, "no confirmation")
        if let choice { model.chooseApply(choice) }
        try expect(model.confirmation?.canSave == true, "cannot save: \(String(describing: model.confirmation?.options.map(\.choice)))")
        model.saveChange()
        try expect(model.confirmation?.step == .waitingForScan(problem: nil), "no badge step")
        await model.badgeScanned(tag)
    }

    private static func stRow(_ standIn: ShiftTaskAdminStandIn, task: String) throws -> ShiftAssignment {
        guard let row = standIn.rows.first(where: { $0.taskID == task }) else { throw Failure(why: "no row for \(task)") }
        return row
    }

    // MARK: (st1) decoding

    static func stDecode() async throws -> String? {
        let list = #"""
        { "ok": true, "today": "2026-12-07", "extra": { "x": 1 },
          "assignments": [
            { "id": "AAAAAAAA-0000-4000-8000-000000000001", "task_id": null, "text": "Refill", "shift": "closing",
              "repeat": "weekly", "on_date": null, "weekdays": [5, 1, 1, 9], "starts_on": "2026-12-01", "ends_on": "nope",
              "skip_dates": ["2026-12-04", 7, "2026-12-04"], "at_time": "14:30:00", "note": 42,
              "employee_id": "BBBBBBBB-0000-4000-8000-000000000002", "employee_name": "Ana Rivera",
              "created_at": "2026-12-01T10:00:00.000001Z", "updated_at": "2026-12-06T15:12:00.123456+00:00",
              "updated_by_name": "Ada", "new_key": true },
            { "id": "x2", "repeat": "monthly" },
            { "repeat": "once" },
            "junk",
            { "id": "x3", "task_id": "t1", "repeat": "once", "on_date": "2026-12-07" }
          ],
          "days": {
            "2026-12-07": [
              { "key": "x3", "task_id": "t1", "text": "Wipe", "when": null, "part": "cleaning", "group_title": "Red room",
                "time": "08:00", "repeat": "once", "done": { "name": "Ana R.", "at": "2026-12-07T15:12:00Z" } },
              { "key": "x4", "text": "Open", "part": "opening", "done": "yes" },
              { "text": "no key" } ],
            "bad-date": [], "2026-12-08": "not a list" },
          "coordinators": [ { "id": "BBBBBBBB-0000-4000-8000-000000000002", "name": " Ana Rivera " }, { "name": "no id" } ] }
        """#
        guard case .ok(let decoded) = ShiftAdminDecode.list(Data(list.utf8), fallbackToday: "2000-01-01") else {
            throw Failure(why: "list not read")
        }
        try expect(decoded.today == stToday && decoded.assignments.map(\.id) == ["aaaaaaaa-0000-4000-8000-000000000001", "x3"],
                   "rows \(decoded.assignments.map(\.id))")
        let a = decoded.assignments[0]
        try expect(a.weekdays == [1, 5] && a.startsOn == "2026-12-01" && a.endsOn == nil && a.skipDates == ["2026-12-04"],
                   "schedule \(a)")
        try expect(a.atTime == "14:30" && a.note == nil && a.shift == "closing" && a.employeeID == "bbbbbbbb-0000-4000-8000-000000000002",
                   "fields \(a)")
        try expect(a.updatedAt == "2026-12-06T15:12:00.123456+00:00", "stamp not kept raw: \(a.updatedAt ?? "nil")")
        let day = decoded.days[stToday] ?? []
        try expect(day.map(\.key) == ["x3", "x4"], "day \(day.map(\.key))")
        try expect(day[0].when == nil && day[0].done?.name == "Ana R." && day[0].time == "08:00", "item x3 \(day[0])")
        try expect(day[1].when == "opening" && day[1].done == nil, "item x4 falls back to its part \(day[1])")
        try expect(decoded.days["2026-12-08"] == [] && decoded.days["bad-date"] == nil, "days keys")
        try expect(decoded.coordinators == [ShiftCoordinator(id: "bbbbbbbb-0000-4000-8000-000000000002", name: "Ana Rivera")],
                   "coordinators \(decoded.coordinators)")

        let library = #"{"ok":true,"groups":[{"id":"g1","title":"Red room","part":"cleaning","tasks":[{"id":"t1","text":"Wipe"},{"id":"t2"}]},{"id":"g2","title":"Empty","part":"shift","tasks":[]},{"title":"No id","part":"closing","tasks":[{"id":"t3","text":"Lock"}]}]}"#
        guard case .ok(let groups) = ShiftAdminDecode.library(Data(library.utf8)) else { throw Failure(why: "library not read") }
        try expect(groups.map(\.groupID) == ["g1", ""] && groups[0].tasks.map(\.id) == ["t1"] && groups[1].position == 1,
                   "library \(groups)")

        guard case .ok(let editor) = ShiftAdminDecode.editor(Data(#"{"ok":true,"id":"E1","name":"Paloma Reyes","x":1}"#.utf8)),
              editor == ShiftEditorIdentity(id: "e1", name: "Paloma Reyes") else { throw Failure(why: "editor ok") }
        guard case .refused(.notEditor, _) = ShiftAdminDecode.editor(Data(#"{"ok":false,"reason":"not-editor"}"#.utf8)) else {
            throw Failure(why: "editor refused")
        }

        let history = #"{"ok":true,"entries":[{"id":12,"at":"2026-12-07T15:12:00Z","by":"Paloma Reyes","via":"kiosk","action":"skipped","title":"Wipe","dates":["2026-12-07","bad"],"before":{},"after":null},{"id":"11","at":"2026-12-06T15:05:00Z","by":null,"via":"system","action":"added","title":"Lock"},{"at":"no id"}]}"#
        guard case .ok(let entries) = ShiftAdminDecode.history(Data(history.utf8)) else { throw Failure(why: "history not read") }
        try expect(entries.map(\.id) == [12, 11] && entries[0].dates == [stToday] && entries[1].by == nil, "history \(entries)")

        let reasons = ["forbidden", "badge-required", "not-editor", "no-manual", "bad-range", "bad-assignment", "bad-task",
                       "bad-employee", "not-found", "changed", "too-many", "something-new"]
        for raw in reasons {
            guard case .refused(let reason, _) = ShiftAdminDecode.written(Data(#"{"ok":false,"reason":"\#(raw)"}"#.utf8)) else {
                throw Failure(why: "\(raw) not a refusal")
            }
            try expect(reason.raw == raw && (raw != "something-new" || reason == .unknown(raw)), "reason \(raw) read as \(reason)")
        }
        let changed = #"{"ok":false,"reason":"changed","assignment":{"id":"x9","repeat":"daily","text":"Mop","updated_at":"2026-12-07T15:12:00.1+00:00"}}"#
        guard case .refused(.changed, let latest) = ShiftAdminDecode.written(Data(changed.utf8)),
              latest?.updatedAt == "2026-12-07T15:12:00.1+00:00" else { throw Failure(why: "changed carries the row") }
        for junk in ["<html>404</html>", "{}", "[]", #"{"ok":"yes"}"#] {
            guard case .unreadable = ShiftAdminDecode.deleted(Data(junk.utf8)) else { throw Failure(why: "\(junk) read") }
        }
        guard case .ok(nil) = ShiftAdminDecode.written(Data(#"{"ok":true,"assignment":"odd"}"#.utf8)) else {
            throw Failure(why: "ok with an odd row")
        }
        return nil
    }

    // MARK: (st2) which rows apply

    static func stAppliesOn() async throws -> String? {
        let once = ShiftAssignment(id: "o", text: "A", repeats: .once, onDate: stToday)
        let daily = ShiftAssignment(id: "d", taskID: "t1", repeats: .daily, startsOn: "2026-12-08", endsOn: "2026-12-20",
                                    skipDates: ["2026-12-10"])
        let weekly = ShiftAssignment(id: "w", taskID: "t2", repeats: .weekly, weekdays: [1, 5], skipDates: ["2026-12-08"])
        let checks: [(ShiftAssignment, String, Bool)] = [
            (once, stToday, true), (once, "2026-12-08", false),
            (daily, stToday, false), (daily, "2026-12-08", true), (daily, "2026-12-10", false),
            (daily, "2026-12-20", true), (daily, "2026-12-21", false),
            (weekly, stToday, true), (weekly, "2026-12-08", false), (weekly, "2026-12-11", true), (weekly, "nope", false),
        ]
        for (row, date, want) in checks {
            try expect(ShiftAdmin.appliesOn(row, date) == want, "\(row.id) on \(date) should be \(want)")
        }
        try expect(ShiftAdmin.skippedOn([once, daily, weekly], taskID: "t1", date: "2026-12-10").map(\.id) == ["d"], "skipped daily")
        try expect(ShiftAdmin.skippedOn([once, daily, weekly], taskID: "t1", date: "2026-12-11").isEmpty, "not skipped")
        try expect(ShiftAdmin.skippedOn([once, daily, weekly], taskID: "t2", date: "2026-12-08").isEmpty,
                   "a skip on a day it would not apply")
        let items = [ShiftDayItem(key: "a", taskID: "t1", text: "A"), ShiftDayItem(key: "b", taskID: "t1", text: "A"),
                     ShiftDayItem(key: "c", text: "Own")]
        let ticked = ShiftAdmin.tickedOn(items)
        try expect(ticked.count == 1 && ticked["t1"]?.map(\.key) == ["a", "b"], "ticked \(ticked)")
        return nil
    }

    // MARK: (st3) weeks and days

    static func stWeekHelpers() async throws -> String? {
        try expect(ShiftAdmin.isoWeekday(stToday) == 1 && ShiftAdmin.isoWeekday("2026-12-13") == 7, "weekday")
        let week = ShiftAdmin.weekOf("2026-12-10")
        try expect(week.first == stToday && week.last == "2026-12-13" && week.count == 7, "week \(week)")
        try expect(ShiftAdmin.weekLabel(week) == "Dec 7 to 13", "label \(ShiftAdmin.weekLabel(week))")
        let monthEnd = ShiftAdmin.weekOf("2026-12-01")
        try expect(monthEnd.first == "2026-11-30" && ShiftAdmin.weekLabel(monthEnd) == "Nov 30 to Dec 6", "month end \(monthEnd)")
        let yearEnd = ShiftAdmin.weekOf("2026-12-31")
        try expect(yearEnd.first == "2026-12-28" && yearEnd.last == "2027-01-03", "year end \(yearEnd)")
        try expect(ShiftAdmin.weekLabel(yearEnd) == "Dec 28, 2026 to Jan 3, 2027", "year label \(ShiftAdmin.weekLabel(yearEnd))")
        let moves: [(String, Int, String)] = [
            ("2026-02-28", 1, "2026-03-01"), ("2028-02-28", 1, "2028-02-29"), ("2026-03-07", 1, "2026-03-08"),
            ("2026-03-08", 1, "2026-03-09"), ("2026-11-01", 1, "2026-11-02"), ("2026-12-31", 1, "2027-01-01"),
            (stToday, -7, "2026-11-30"),
        ]
        for (from, days, want) in moves {
            try expect(ShiftAdmin.addDays(from, days) == want, "\(from) + \(days) = \(ShiftAdmin.addDays(from, days))")
        }
        try expect(ShiftAdmin.cleanDate("2026-02-30") == nil && ShiftAdmin.cleanDate("2026-2-3") == nil
                   && ShiftAdmin.cleanDate("2028-02-29") == "2028-02-29", "clean dates")
        try expect(ShiftAdmin.longDay(stToday, today: stToday) == "Monday, Dec 7"
                   && ShiftAdmin.longDay(stToday, today: "2027-01-02") == "Monday, Dec 7, 2026", "long day")
        try expect(ShiftAdmin.shortDay(stToday, today: stToday) == "Mon, Dec 7", "short day")
        let cell = ShiftAdmin.dayCell("2026-12-08", today: stToday)
        try expect(cell.label == "Tue" && cell.number == "8" && !cell.isToday
                   && ShiftAdmin.dayCell(stToday, today: stToday).label == "Today", "cells")
        try expect(ShiftAdmin.today(now: stNow) == stToday, "today")
        return nil
    }

    // MARK: (st4) wording

    static func stWording() async throws -> String? {
        let repeats: [(ShiftRepeat, [Int], String?, String?, String)] = [
            (.once, [], nil, nil, "This day only"),
            (.daily, [], nil, nil, "Every day"),
            (.weekly, [1, 2, 3, 4, 5], nil, nil, "Every weekday"),
            (.weekly, [5, 1], nil, nil, "Every Monday and Friday"),
            (.weekly, [1, 3, 5], nil, nil, "Every Monday, Wednesday and Friday"),
            (.weekly, [1, 2, 3, 4, 5, 6, 7], nil, nil, "Every day"),
            (.daily, [], "2026-12-08", "2026-12-20", "Every day from Dec 8 until Dec 20"),
        ]
        for (kind, days, from, until, want) in repeats {
            let got = ShiftAdmin.describeRepeat(kind, weekdays: days, startsOn: from, endsOn: until)
            try expect(got == want, "repeat \(got) != \(want)")
        }
        let person = "bbbbbbbb-0000-4000-8000-000000000002"
        let row = ShiftAssignment(id: "w", taskID: "t1", repeats: .weekly, weekdays: [1, 5], note: "Use the blue cloths",
                                  employeeID: person, employeeName: "Ana Rivera")
        let item = ShiftDayItem(key: "w", taskID: "t1", text: "Open", time: "08:00", when: "opening", repeats: .weekly, employeeID: person)
        let facts = ShiftAdmin.factsLine(item: item, row: row, date: stToday, today: stToday)
        try expect(facts == "8:00 AM · Opening shift · For Ana Rivera · Every Monday and Friday · Use the blue cloths · Not done yet",
                   "facts \(facts)")
        let done = ShiftDone(name: "Ana R.", at: "2026-12-07T15:12:00Z")
        try expect(ShiftAdmin.doneLine(done, date: stToday) == "Done, Ana R. 9:12 AM", "done \(ShiftAdmin.doneLine(done, date: stToday))")
        try expect(ShiftAdmin.doneLine(done, date: "2026-12-08") == "Done, Ana R. Mon 9:12 AM", "done another day")
        let items = [item, ShiftDayItem(key: "x", text: "B", done: done)]
        try expect(ShiftAdmin.progressLine(items, date: stToday, today: stToday) == "1 of 2 done so far today"
                   && ShiftAdmin.progressLine(items, date: stToday, today: "2026-12-08") == "1 of 2 were done"
                   && ShiftAdmin.progressLine(items, date: "2026-12-08", today: stToday) == "", "progress")
        try expect(ShiftAdmin.countLine(0) == "Nothing assigned yet" && ShiftAdmin.countLine(1) == "1 task assigned"
                   && ShiftAdmin.countLine(4) == "4 tasks assigned", "counts")
        try expect(ShiftAdmin.dayHeading(stToday, today: stToday) == "Assigned for Monday, Dec 7", "heading")

        func entry(_ by: String?, _ via: String, _ action: String, dates: [String] = [], at: String = "2026-12-07T15:12:00Z") -> ShiftHistoryEntry {
            ShiftHistoryEntry(id: 1, at: at, by: by, via: via, action: action, title: "Wipe the mirror", dates: dates)
        }
        let lines = [
            ShiftAdmin.historySentence(entry("Paloma Reyes", "kiosk", "added"), today: stToday),
            ShiftAdmin.historySentence(entry("chair@example.com", "web", "changed"), today: stToday),
            ShiftAdmin.historySentence(entry(nil, "system", "removed"), today: stToday),
            ShiftAdmin.historySentence(entry("Iris Montoya", "kiosk", "skipped", dates: [stToday]), today: stToday),
            ShiftAdmin.historySentence(entry("Iris Montoya", "kiosk", "unskipped", dates: [stToday]), today: stToday),
        ]
        try expect(lines == [
            "Paloma Reyes added Wipe the mirror",
            "An admin account changed Wipe the mirror",
            "An automatic update removed Wipe the mirror",
            "Iris Montoya took Wipe the mirror off Monday, Dec 7",
            "Iris Montoya put Wipe the mirror back on Monday, Dec 7",
        ], "history \(lines)")
        let row1 = ShiftAdmin.historyRow(entry("Paloma Reyes", "kiosk", "added"), today: stToday)
        let row2 = ShiftAdmin.historyRow(entry("x@y.z", "web", "added", at: "2026-12-06T15:05:00Z"), today: stToday)
        try expect(row1.when == "Today 9:12 AM" && row1.place == "on the time clock iPad", "history when \(row1)")
        try expect(row2.when == "Dec 6, 9:05 AM" && row2.place == "in the admin portal", "history when \(row2)")
        let at = SupabaseDate.parse("2026-12-07T20:41:00Z") ?? Date()
        try expect(ShiftAdmin.updatedLine(at) == "Updated 2:41 PM", "updated \(ShiftAdmin.updatedLine(at))")
        try expect(ShiftAdmin.offlineLine(asOf: at) == "No connection. This is the list as of 2:41 PM. Changes need the internet.",
                   "offline line")
        try expect(ShiftAdmin.partialLine(saved: 3, total: 6, assigning: true, badgeRemoved: false)
                   == "3 of 6 tasks were assigned. The list shows what was saved.", "partial")
        try expect(ShiftAdmin.partialLine(saved: 3, total: 6, assigning: true, badgeRemoved: true)
                   == "3 of 6 tasks were assigned before this badge was taken off the list. The list shows what was saved.",
                   "partial badge")
        let copy = [ShiftAdmin.introLine, ShiftAdmin.warningLine, ShiftAdmin.notEditorLine, ShiftAdmin.droppedLine,
                    ShiftAdmin.changedEditorLine, ShiftAdmin.changedOneTapLine, ShiftAdmin.cachedPlanLine,
                    ShiftAdmin.notSwitchedOnLine, ShiftAdmin.emptyRepeatingLine, ShiftAdmin.savedLine("A B")]
            + ShiftAdmin.partHints.values + lines
        try expect(!copy.contains { $0.contains("\u{2014}") }, "an em dash in the copy")
        return nil
    }

    // MARK: (st5) the form

    static func stForm() async throws -> String? {
        var form = ShiftAdmin.newForm(date: stToday)
        try expect(ShiftAdmin.formProblems(form).text == "Write the task.", "empty text")
        form.text = String(repeating: "x", count: 214)
        form.note = String(repeating: "n", count: 91)
        var problems = ShiftAdmin.formProblems(form)
        try expect(problems.text == "Keep the task under 200 characters. It has 214."
                   && problems.note == "Keep the note to 80 characters. It has 91.", "lengths \(problems)")
        form = ShiftAdmin.switchRepeat(ShiftAdmin.newForm(date: stToday, taskID: "t1"), to: .weekly, date: stToday)
        try expect(form.weekdays == [1] && ShiftAdmin.formProblems(form).isEmpty, "weekly starts on D's weekday \(form)")
        form = ShiftAdmin.toggleWeekday(form, day: 5, on: true)
        try expect(form.weekdays == [1, 5], "toggle on")
        form = ShiftAdmin.toggleWeekday(ShiftAdmin.toggleWeekday(form, day: 1, on: false), day: 5, on: false)
        try expect(ShiftAdmin.formProblems(form).weekdays == "Tick at least one day of the week.", "no weekday")
        form = ShiftAdmin.switchRepeat(form, to: .daily, date: stToday)
        form.startsOn = "2026-12-10"
        form.endsOn = "2026-12-08"
        problems = ShiftAdmin.formProblems(form)
        try expect(problems.endsOn == "Until must be on or after From." && problems.text == nil, "bounds \(problems)")

        var own = ShiftAdmin.newForm(date: stToday)
        own.text = "  Refill the water station "
        own.atTime = "14:30"
        own.note = "   "
        let once = ShiftAdmin.formToAssignment(own)
        try expect(once.text == "Refill the water station" && once.onDate == stToday && once.weekdays == nil
                   && once.startsOn == nil && once.note == nil && once.atTime == "14:30", "once \(once)")
        own = ShiftAdmin.switchRepeat(own, to: .weekly, date: stToday)
        own.startsOn = "2026-12-08"
        let weekly = ShiftAdmin.formToAssignment(own)
        try expect(weekly.repeats == .weekly && weekly.weekdays == [1] && weekly.onDate == nil && weekly.startsOn == "2026-12-08",
                   "weekly \(weekly)")
        own = ShiftAdmin.switchRepeat(own, to: .daily, date: stToday)
        own.employeeID = "bbbbbbbb-0000-4000-8000-000000000002"
        let daily = ShiftAdmin.formToAssignment(own)
        try expect(daily.repeats == .daily && daily.weekdays == nil && daily.startsOn == "2026-12-08"
                   && daily.employeeID == "bbbbbbbb-0000-4000-8000-000000000002", "daily \(daily)")
        let back = ShiftAdmin.switchRepeat(own, to: .once, date: "2026-12-09")
        try expect(ShiftAdmin.formToAssignment(back).onDate == "2026-12-09" && ShiftAdmin.formToAssignment(back).startsOn == nil,
                   "back to once")

        let created = once.savePayload(ifUpdatedAt: nil)
        try expect(Set(created.keys).isSubset(of: ShiftAssignmentDraft.saveKeys) && created["id"] == nil
                   && created["if_updated_at"] == nil && created["repeat"] == .string("once"), "create payload \(created)")
        let row = ShiftAssignment(id: "r1", taskID: "t1", repeats: .weekly, weekdays: [1, 5], skipDates: [stToday],
                                  atTime: "08:00", employeeName: "Ana", createdAt: "x", updatedAt: stStamp)
        let rowForm = ShiftAdmin.formFrom(row)
        try expect(rowForm.id == "r1" && rowForm.text == "" && rowForm.weekdays == [1, 5] && rowForm.skipDates == [stToday],
                   "formFrom \(rowForm)")
        let edit = ShiftAdmin.formToAssignment(rowForm).savePayload(ifUpdatedAt: row.updatedAt)
        try expect(Set(edit.keys).isSubset(of: ShiftAssignmentDraft.saveKeys) && edit["id"] == .string("r1")
                   && edit["if_updated_at"] == .string(stStamp) && edit["skip_dates"] == .array([.string(stToday)])
                   && edit["text"] == .null, "edit payload \(edit)")
        let over = ShiftAdmin.formToAssignment(rowForm).overridePayload(ifUpdatedAt: stStamp)
        try expect(Set(over.keys) == ShiftAssignmentDraft.overrideKeys, "override keys \(over.keys.sorted())")
        return nil
    }

    // MARK: (st6) the planner, row by row

    private static func stContext(date: String? = "2026-12-07", items: [ShiftDayItem] = [], rows: [ShiftAssignment] = [])
        -> ShiftPlanContext {
        ShiftPlanContext(date: date, today: stToday, items: items, assignments: rows,
                         library: ShiftLibraryIndex(ShiftTaskAdminDemo.library), coordinators: ShiftTaskAdminDemo.coordinators)
    }

    private static func stPayload(_ call: ShiftBackendCall?) -> [String: ShiftJSON] {
        switch call {
        case .save(let payload)?, .override(_, _, let payload)?: return payload
        default: return [:]
        }
    }

    static func stPlannerTable() async throws -> String? {
        // Adds a task.
        var draft = ShiftAdmin.formToAssignment({ var f = ShiftAdmin.newForm(date: stToday); f.text = "Refill"; f.atTime = "14:30"; return f }())
        var plan = ShiftAdmin.plan(.add(draft), context: stContext())
        try expect(plan.summary == ["Add Refill at 2:30 PM"], "add summary \(plan.summary)")
        try expect(plan.options.map(\.label) == ["Just Monday, Dec 7", "Every Monday", "Every day"], "add options \(plan.options)")
        try expect(plan.calls(for: nil).isEmpty, "a call without an answer")
        var p = stPayload(plan.calls(for: .justThisDay).first)
        try expect(p["repeat"] == .string("once") && p["on_date"] == .string(stToday) && p["id"] == nil, "just \(p)")
        p = stPayload(plan.calls(for: .everyWeekday).first)
        try expect(p["repeat"] == .string("weekly") && p["weekdays"] == .array([.int(1)]) && p["starts_on"] == .null
                   && p["on_date"] == .null, "every Monday \(p)")
        p = stPayload(plan.calls(for: .everyDay).first)
        try expect(p["repeat"] == .string("daily") && p["starts_on"] == .null && p["weekdays"] == .null, "every day \(p)")
        plan = ShiftAdmin.plan(.add(draft), context: stContext(date: "2026-12-09"))
        p = stPayload(plan.calls(for: .everyDay).first)
        try expect(p["starts_on"] == .string("2026-12-09"), "a later D starts there \(p)")
        try expect(plan.isAssigning(.everyDay), "adds are assigning")
        draft.repeats = .weekly
        draft.weekdays = [1, 5]
        draft.onDate = nil
        plan = ShiftAdmin.plan(.add(draft), context: stContext())
        try expect(!plan.asksQuestion && plan.sentence == "Repeats every Monday and Friday." && plan.calls(for: nil).count == 1,
                   "set to weekly: no question \(plan)")

        // Changes a one-day task.
        let once = ShiftAssignment(id: "o1", text: "Refill", repeats: .once, onDate: stToday, updatedAt: stStamp)
        var edited = ShiftAdmin.draftFrom(once)
        edited.note = "Before noon"
        plan = ShiftAdmin.plan(.edit(original: once, draft: edited), context: stContext(rows: [once]))
        try expect(plan.options.count == 3 && plan.summary.first == "Change Refill" && plan.summary.contains("Note: added"),
                   "edit once \(plan.summary)")
        p = stPayload(plan.calls(for: .justThisDay).first)
        try expect(p["id"] == .string("o1") && p["if_updated_at"] == .string(stStamp) && p["repeat"] == .string("once"), "edit just \(p)")
        p = stPayload(plan.calls(for: .everyDay).first)
        try expect(p["id"] == .string("o1") && p["if_updated_at"] == .string(stStamp) && p["repeat"] == .string("daily"), "edit every \(p)")

        // Changes time, shift, person, note or words of a repeating task.
        let weekly = ShiftAssignment(id: "w1", taskID: "demo-desk-2", repeats: .weekly, weekdays: [1, 5], updatedAt: stStamp)
        var weeklyDraft = ShiftAdmin.draftFrom(weekly)
        weeklyDraft.atTime = "09:30"
        let doneItem = ShiftDayItem(key: "w1", taskID: "demo-desk-2", text: "Answer", done: ShiftDone(name: "Ana R.", at: "2026-12-07T15:12:00Z"))
        plan = ShiftAdmin.plan(.edit(original: weekly, draft: weeklyDraft), context: stContext(items: [doneItem], rows: [weekly]))
        try expect(plan.options.map(\.label) == ["Just Monday, Dec 7", "Every day it repeats (every Monday and Friday)"],
                   "repeating options \(plan.options)")
        guard case .override(let id, let date, let payload)? = plan.calls(for: .justThisDay).first else {
            throw Failure(why: "just this day is not an override")
        }
        try expect(id == "w1" && date == stToday && Set(payload.keys) == ShiftAssignmentDraft.overrideKeys
                   && payload["if_updated_at"] == .string(stStamp) && payload["at_time"] == .string("09:30"), "override \(payload)")
        p = stPayload(plan.calls(for: .everyDayItRepeats).first)
        try expect(p["id"] == .string("w1") && p["if_updated_at"] == .string(stStamp), "every day it repeats \(p)")
        try expect(plan.note(for: .justThisDay) == ShiftAdmin.alreadyTickedLine && plan.note(for: .everyDayItRepeats) == nil,
                   "already ticked")
        var scheduleDraft = weeklyDraft
        scheduleDraft.weekdays = [1]
        plan = ShiftAdmin.plan(.edit(original: weekly, draft: scheduleDraft), context: stContext(rows: [weekly]))
        try expect(!plan.asksQuestion && plan.sentence == "Repeats every Monday." && plan.calls(for: nil).count == 1,
                   "a schedule change asks nothing \(plan)")
        plan = ShiftAdmin.plan(.edit(original: weekly, draft: weeklyDraft), context: stContext(date: nil, rows: [weekly]))
        try expect(!plan.asksQuestion && plan.sentence == ShiftAdmin.everyDaySentence, "Repeating tab \(plan)")

        // Removes.
        plan = ShiftAdmin.plan(.remove(once), context: stContext(rows: [once]))
        try expect(!plan.asksQuestion && plan.calls(for: nil) == [.delete(id: "o1")]
                   && plan.sentence == "This applies to Monday, Dec 7 only." && plan.deleteStamps["o1"] == stStamp, "remove once \(plan)")
        plan = ShiftAdmin.plan(.remove(weekly), context: stContext(rows: [weekly]))
        try expect(plan.calls(for: .justThisDay) == [.skip(id: "w1", date: stToday, skip: true)]
                   && plan.calls(for: .everyDayItRepeats) == [.delete(id: "w1")], "remove repeating \(plan)")
        plan = ShiftAdmin.plan(.remove(weekly), context: stContext(date: nil, rows: [weekly]))
        try expect(!plan.asksQuestion && plan.calls(for: nil) == [.delete(id: "w1")], "remove from the Repeating tab")

        // Brings a skipped task back; removes it every day.
        plan = ShiftAdmin.plan(.bringBack([weekly], date: stToday), context: stContext())
        try expect(!plan.asksQuestion && plan.calls(for: nil) == [.skip(id: "w1", date: stToday, skip: false)]
                   && plan.sentence == "This brings it back for Monday, Dec 7 only.", "bring back \(plan)")
        plan = ShiftAdmin.plan(.removeEveryDay([weekly]), context: stContext())
        try expect(!plan.asksQuestion && plan.calls(for: nil) == [.delete(id: "w1")] && plan.sentence == ShiftAdmin.everyDaySentence,
                   "remove every day")
        return nil
    }

    // MARK: (st7) All and None on a mixed group

    static func stPlannerTicks() async throws -> String? {
        let oneDay = ShiftAssignment(id: "a", taskID: "demo-red-1", repeats: .once, onDate: stToday, updatedAt: "s1")
        let repeating = ShiftAssignment(id: "b", taskID: "demo-red-2", repeats: .daily, updatedAt: "s2")
        let items = [ShiftDayItem(key: "a", taskID: "demo-red-1", text: "Wipe the mirror"),
                     ShiftDayItem(key: "b", taskID: "demo-red-2", text: "Wipe down mats and props")]
        let context = stContext(items: items, rows: [oneDay, repeating])

        var plan = ShiftAdmin.plan(.ticks(adds: ["demo-red-3"], removes: []), context: context)
        try expect(plan.options.map(\.choice) == [.justThisDay, .everyDay] && plan.summary == ["Add Sweep the floor"], "All \(plan.summary)")
        try expect(stPayload(plan.calls(for: .justThisDay).first)["repeat"] == .string("once")
                   && stPayload(plan.calls(for: .everyDay).first)["repeat"] == .string("daily"), "All calls")

        plan = ShiftAdmin.plan(.ticks(adds: [], removes: ["demo-red-1", "demo-red-2"]), context: context)
        try expect(plan.calls(for: .justThisDay) == [.delete(id: "a"), .skip(id: "b", date: stToday, skip: true)],
                   "None just \(plan.calls(for: .justThisDay))")
        try expect(plan.calls(for: .everyDay) == [.delete(id: "a"), .delete(id: "b")], "None every day")
        try expect(plan.deleteStamps == ["a": "s1", "b": "s2"] && plan.summary.first == "Remove 2 tasks", "None \(plan)")

        plan = ShiftAdmin.plan(.ticks(adds: ["demo-red-3", "demo-open-2"], removes: ["demo-red-1"]), context: context)
        try expect(plan.summary == ["Add 2 tasks, remove 1", "Add Sweep the floor", "Add Start the check-in iPad and the speakers",
                                    "Remove Wipe the mirror"], "mixed \(plan.summary)")
        try expect(plan.calls(for: .justThisDay).count == 3 && !plan.isAssigning(.justThisDay), "mixed calls")

        plan = ShiftAdmin.plan(.ticks(adds: ["demo-red-1", "demo-red-2", "demo-red-3"], removes: []), context: stContext())
        try expect(plan.summary.first == "Assign 3 tasks from Red room" && plan.isAssigning(.justThisDay), "group headline \(plan.summary)")
        return nil
    }

    // MARK: (st8) the live backend's requests

    static func stLiveRequests() async throws -> String? {
        let h = await signedInHarness()
        defer { h.cleanup() }
        let backend = ShiftTaskAdminLiveBackend(api: h.engine.api, isConfigured: { true })
        let row = #"{"id":"aaaaaaaa-0000-4000-8000-000000000001","repeat":"once","text":"Refill","on_date":"2026-12-07","updated_at":"2026-12-07T15:12:00.000002+00:00"}"#
        h.server.answerRPC(ShiftAdminRPC.list, body: #"{"ok":true,"today":"2026-12-07","assignments":[],"days":{},"coordinators":[]}"#)
        h.server.answerRPC(ShiftAdminRPC.library, body: #"{"ok":true,"groups":[]}"#)
        h.server.answerRPC(ShiftAdminRPC.history, body: #"{"ok":true,"entries":[]}"#)
        h.server.answerRPC(ShiftAdminRPC.editorCheck, body: #"{"ok":true,"id":"e1","name":"Paloma Reyes"}"#)
        h.server.answerRPC(ShiftAdminRPC.save, body: #"{"ok":true,"assignment":\#(row)}"#)
        h.server.answerRPC(ShiftAdminRPC.delete, body: #"{"ok":true}"#)
        h.server.answerRPC(ShiftAdminRPC.skip, body: #"{"ok":true,"assignment":\#(row)}"#)
        h.server.answerRPC(ShiftAdminRPC.override, body: #"{"ok":true,"assignment":\#(row),"original":\#(row)}"#)

        let scan = " 0019990101\n"
        let tag = "0019990101"
        let edit = ShiftAssignmentDraft(id: "aaaaaaaa-0000-4000-8000-000000000001", text: "Refill", repeats: .once, onDate: stToday)
            .savePayload(ifUpdatedAt: stStamp)
        let override = ShiftAssignmentDraft(text: "Refill", atTime: "09:30").overridePayload(ifUpdatedAt: stStamp)
        _ = try await backend.list(from: stToday, to: "2026-12-13")
        _ = try await backend.library()
        _ = try await backend.history(limit: 50, before: 7)
        let editor = try await backend.checkEditor(badge: scan)
        let saved = try await backend.save(edit, badge: scan)
        try await backend.delete(id: "aaaaaaaa-0000-4000-8000-000000000001", badge: scan)
        _ = try await backend.skip(id: "aaaaaaaa-0000-4000-8000-000000000001", date: stToday, skip: true, badge: scan)
        _ = try await backend.override(id: "aaaaaaaa-0000-4000-8000-000000000001", date: stToday, assignment: override, badge: scan)
        try expect(editor.name == "Paloma Reyes" && saved?.updatedAt == "2026-12-07T15:12:00.000002+00:00", "answers")

        let calls = h.server.rpcCalls
        let names = [ShiftAdminRPC.list, ShiftAdminRPC.library, ShiftAdminRPC.history, ShiftAdminRPC.editorCheck,
                     ShiftAdminRPC.save, ShiftAdminRPC.delete, ShiftAdminRPC.skip, ShiftAdminRPC.override]
        try expect(calls.map(\.function) == names, "functions \(calls.map(\.function))")
        let keys: [Set<String>] = [
            ["p_slug", "p_from", "p_to"], ["p_slug"], ["p_slug", "p_limit", "p_before"], ["p_slug", "p_badge"],
            ["p_slug", "p_assignment", "p_badge"], ["p_slug", "p_id", "p_badge"],
            ["p_slug", "p_id", "p_date", "p_skip", "p_badge"], ["p_slug", "p_id", "p_date", "p_assignment", "p_badge"],
        ]
        for (call, want) in zip(calls, keys) {
            try expect(Set(call.params.keys) == want, "\(call.function) keys \(call.params.keys.sorted())")
            try expect(call.params["p_slug"] as? String == "studio", "\(call.function) slug")
        }
        for call in calls[3...] {
            try expect(call.params["p_badge"] as? String == tag, "\(call.function) badge not the normalized scan")
        }
        try expect(calls[0].params["p_from"] as? String == stToday && calls[0].params["p_to"] as? String == "2026-12-13", "range")
        try expect(calls[2].params["p_before"] as? Int == 7 && calls[2].params["p_limit"] as? Int == 50, "paging")
        let sentEdit = calls[4].params["p_assignment"] as? [String: Any] ?? [:]
        try expect(Set(sentEdit.keys) == Set(edit.keys) && Set(sentEdit.keys).isSubset(of: ShiftAssignmentDraft.saveKeys),
                   "save keys \(sentEdit.keys.sorted())")
        try expect(sentEdit["if_updated_at"] as? String == stStamp && sentEdit["shift"] is NSNull, "save values \(sentEdit)")
        let sentOverride = calls[7].params["p_assignment"] as? [String: Any] ?? [:]
        try expect(Set(sentOverride.keys) == ShiftAssignmentDraft.overrideKeys && sentOverride["at_time"] as? String == "09:30",
                   "override keys \(sentOverride.keys.sorted())")
        try expect(calls[6].params["p_skip"] as? Bool == true && calls[6].params["p_date"] as? String == stToday, "skip values")

        // No write, and no badge check, goes out without a badge.
        let before = h.server.requests.count
        for blank in ["", "  \n", ":::"] {
            let errors = [
                await stError { _ = try await backend.save(edit, badge: blank) },
                await stError { try await backend.delete(id: "x", badge: blank) },
                await stError { _ = try await backend.skip(id: "x", date: stToday, skip: true, badge: blank) },
                await stError { _ = try await backend.override(id: "x", date: stToday, assignment: override, badge: blank) },
                await stError { _ = try await backend.checkEditor(badge: blank) },
            ]
            try expect(errors.allSatisfy { $0 == .missingBadge }, "blank badge \(errors)")
        }
        try expect(h.server.requests.count == before, "a request went out without a badge")
        return nil
    }

    // MARK: (st9) the live backend's failures

    static func stLiveFailures() async throws -> String? {
        let h = await signedInHarness()
        defer { h.cleanup() }
        let backend = ShiftTaskAdminLiveBackend(api: h.engine.api, isConfigured: { true })
        h.server.answerRPC(ShiftAdminRPC.editorCheck, status: 404,
                           body: #"{"code":"PGRST202","message":"Could not find the function public.studio_ops_editor_check"}"#)
        var error = await stError { _ = try await backend.checkEditor(badge: "1") }
        try expect(error == .notSwitchedOn, "PGRST202 \(String(describing: error))")
        h.server.answerRPC(ShiftAdminRPC.list, status: 404, body: #"{"message":"Not found"}"#)
        error = await stError { _ = try await backend.list(from: stToday, to: stToday) }
        try expect(error == .unexpected(status: 404), "a plain 404 is not 'not switched on' \(String(describing: error))")

        h.server.answerRPC(ShiftAdminRPC.save, body: #"{"ok":false,"reason":"changed","assignment":{"id":"x1","repeat":"daily","text":"Mop","updated_at":"2026-12-07T15:12:00.000004+00:00"}}"#)
        error = await stError { _ = try await backend.save(["text": .string("Mop")], badge: "1") }
        guard case .refused(.changed, let latest)? = error, latest?.updatedAt == "2026-12-07T15:12:00.000004+00:00" else {
            throw Failure(why: "changed \(String(describing: error))")
        }
        h.server.answerRPC(ShiftAdminRPC.delete, body: #"{"ok":false,"reason":"not-editor"}"#)
        error = await stError { try await backend.delete(id: "x1", badge: "1") }
        try expect(error == .refused(.notEditor, latest: nil), "not-editor \(String(describing: error))")

        h.server.script("POST", ShiftAdminRPC.skip, status: 503)
        error = await stError { _ = try await backend.skip(id: "x1", date: stToday, skip: true, badge: "1") }
        try expect(error == .cannotTellIfSaved, "5xx on a write \(String(describing: error))")

        h.server.offline = true
        error = await stError { _ = try await backend.list(from: stToday, to: stToday) }
        try expect(error == .noConnection, "offline read \(String(describing: error))")
        error = await stError { _ = try await backend.save(["text": .string("Mop")], badge: "1") }
        try expect(error == .cannotTellIfSaved, "offline write \(String(describing: error))")
        h.server.offline = false

        let before = h.server.requests.count
        let off = ShiftTaskAdminLiveBackend(api: h.engine.api, isConfigured: { false })
        error = await stError { _ = try await off.library() }
        try expect(error == .notConfigured, "not configured \(String(describing: error))")
        let offline = ShiftTaskAdminLiveBackend(api: h.engine.api, isConfigured: { true }, isOnline: { false })
        error = await stError { _ = try await offline.save(["text": .string("Mop")], badge: "1") }
        try expect(error == .noConnection && h.server.requests.count == before, "known offline sends nothing")

        // The 12 second limit (shortened here): a read is "no connection",
        // a write cannot tell whether it saved.
        let suite = "lsp.selftest.st-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let slowAPI = SupabaseAPI(transport: ShiftAdminSlowTransport(), credentials: CredentialStore(keychain: nil, defaultsSuite: suite),
                                  sleeper: { _ in })
        let slow = ShiftTaskAdminLiveBackend(api: slowAPI, timeout: 0.2, isConfigured: { true })
        let started = Date()
        error = await stError { _ = try await slow.list(from: stToday, to: stToday) }
        try expect(error == .noConnection, "slow read \(String(describing: error))")
        error = await stError { try await slow.delete(id: "x1", badge: "1") }
        try expect(error == .cannotTellIfSaved, "slow write \(String(describing: error))")
        try expect(Date().timeIntervalSince(started) < 3, "the limit did not cut the calls short")
        try expect(ShiftTaskAdminLiveBackend(api: slowAPI, isConfigured: { true }).timeout == 12, "default limit")
        return nil
    }

    // MARK: (st10) the stand-in follows the server's rules

    static func stStandInRules() async throws -> String? {
        let standIn = ShiftTaskAdminStandIn(now: { stNow })
        let tag = ShiftTaskAdminDemo.editorTag
        func refused(_ payload: [String: ShiftJSON]) async -> ShiftAdminReason? {
            await stError { _ = try await standIn.save(payload, badge: tag) }?.reason
        }
        let good: [String: ShiftJSON] = ["text": .string("Mop"), "repeat": .string("once"), "on_date": .string(stToday)]
        var bad = good
        bad["colour"] = .string("red")
        try expect(await refused(bad) == .badAssignment, "unknown key")
        bad = good
        bad["task_id"] = .string("demo-red-1")
        try expect(await refused(bad) == .badAssignment, "both task and text")
        try expect(await refused(["task_id": .string("nope"), "repeat": .string("once"), "on_date": .string(stToday)]) == .badTask, "bad task")
        bad = good
        bad["employee_id"] = .string("6c1d0000-0000-4000-8000-0000000000ff")
        try expect(await refused(bad) == .badEmployee, "bad employee")
        try expect(await refused(["text": .string("Mop"), "repeat": .string("once")]) == .badAssignment, "once without a day")
        try expect(await refused(["text": .string("Mop"), "repeat": .string("weekly"), "weekdays": .array([])]) == .badAssignment,
                   "weekly without days")
        let badge = await stError { _ = try await standIn.save(good, badge: ShiftTaskAdminDemo.otherTag) }
        try expect(badge == .refused(.notEditor, latest: nil) && standIn.rows.isEmpty, "not-editor wrote \(String(describing: badge))")

        guard let row = try await standIn.save(good, badge: tag) else { throw Failure(why: "no row") }
        let stamp = row.updatedAt ?? ""
        var edit = ShiftAdmin.draftFrom(row).savePayload(ifUpdatedAt: stamp)
        edit["note"] = .string("First")
        guard let next = try await standIn.save(edit, badge: tag) else { throw Failure(why: "no edit") }
        try expect((next.updatedAt ?? "") > stamp && next.updatedByName == ShiftTaskAdminDemo.editorName, "stamp moved \(next)")
        let stale = await stError { _ = try await standIn.save(edit, badge: tag) }
        guard case .refused(.changed, let latest)? = stale, latest?.note == "First" else { throw Failure(why: "stale stamp \(String(describing: stale))") }
        let skipOnce = await stError { _ = try await standIn.skip(id: row.id, date: stToday, skip: true, badge: tag) }
        try expect(skipOnce == .refused(.badAssignment, latest: nil), "skip of a one-day row")

        let daily = try await standIn.save(["task_id": .string("demo-open-1"), "repeat": .string("daily"),
                                            "shift": .string("closing")], badge: tag)
        try expect(daily?.shift == nil, "an opening task's shift is fixed by its part")
        let wrongDay = await stError {
            _ = try await standIn.override(id: daily?.id ?? "", date: "2026-12-06", assignment: ["task_id": .string("demo-open-1"), "note": .string("x")], badge: tag)
        }
        try expect(wrongDay == nil, "override on a day it applies")
        let skipped = await stError {
            _ = try await standIn.override(id: daily?.id ?? "", date: "2026-12-06", assignment: ["task_id": .string("demo-open-1"), "note": .string("x")], badge: tag)
        }
        try expect(skipped == .refused(.badAssignment, latest: nil), "override on a day it already skips")
        let noTask = await stError {
            _ = try await standIn.override(id: daily?.id ?? "", date: stToday, assignment: ["note": .string("x")], badge: tag)
        }
        try expect(noTask == .refused(.badAssignment, latest: nil), "override without task or words")
        try await standIn.delete(id: "not-there", badge: tag)

        while standIn.rows.count < ShiftAdmin.rowLimit {
            _ = try await standIn.save(good, badge: tag)
        }
        try expect(await refused(good) == .tooMany, "the 300 cap")
        let list = try await standIn.list(from: stToday, to: stToday)
        try expect(list.assignments.count == ShiftAdmin.rowLimit, "rows \(list.assignments.count)")
        let range = await stError { _ = try await standIn.list(from: stToday, to: "2027-03-01") }
        try expect(range == .refused(.badRange, latest: nil), "range")
        try expect(standIn.writeBadges.allSatisfy { !$0.isEmpty }, "a write without a badge")
        return nil
    }

    // MARK: (st11) the model: add, edit, override

    static func stModelAddEdit() async throws -> String? {
        let (model, standIn, kiosk) = await stModel()
        try expect(model.screen == .list && model.canEditDay && model.selectedDate == stToday, "not loaded: \(model.screen)")
        try expect(model.dayItems.count == 6 && model.countLine == "6 tasks assigned"
                   && model.progressLine == "3 of 6 done so far today", "day \(model.dayItems.map(\.text))")
        try expect(model.daySections.map(\.title) == ["Opening shift", "Every shift", "Closing shift"], "sections")
        try expect(model.updatedLine == ShiftAdmin.updatedLine(stNow) && model.repeatingTabTitle == "Repeating tasks (6)",
                   "lines \(model.repeatingTabTitle)")

        // Add an own task, just this day.
        model.openAddOwnTask()
        try expect(!model.canReviewEditorChange && model.editorProblems.text == "Write the task.", "empty form")
        model.updateForm { $0.text = "Fold the yoga blankets"; $0.atTime = "15:00" }
        model.reviewEditorChange()
        try expect(model.confirmation?.summary == ["Add Fold the yoga blankets at 3:00 PM"]
                   && model.confirmation?.options.count == 3 && model.confirmation?.canSave == false, "add confirmation")
        try await stConfirm(model, .justThisDay)
        try expect(model.confirmation == nil && model.editor == nil && !model.holdsBadge, "sheet not closed")
        try expect(model.notice == ShiftTaskAdminModel.Notice(kind: .saved, text: "Saved as Paloma Reyes. The admin portal shows it too."),
                   "notice \(String(describing: model.notice))")
        let added = standIn.rows.first { $0.text == "Fold the yoga blankets" }
        try expect(added?.repeats == .once && added?.onDate == stToday && added?.updatedByName == ShiftTaskAdminDemo.editorName,
                   "added \(String(describing: added))")
        try expect(model.dayItems.contains { $0.text == "Fold the yoga blankets" } && kiosk.count == 1, "list or kiosk not refreshed")

        // Change a one-day task to every Monday.
        guard let water = standIn.rows.first(where: { $0.text == "Refill the water station" }) else { throw Failure(why: "water") }
        model.openEdit(water.id)
        try expect(!model.canReviewEditorChange, "unchanged form can be reviewed")
        model.updateForm { $0.note = "Use the big jug" }
        model.reviewEditorChange()
        try await stConfirm(model, .everyWeekday)
        let water2 = standIn.rows.first { $0.id == water.id }
        try expect(water2?.repeats == .weekly && water2?.weekdays == [1] && water2?.note == "Use the big jug"
                   && water2?.startsOn == nil, "every Monday \(String(describing: water2))")

        // A repeating task changed for this day only: an override.
        let desk = try stRow(standIn, task: "demo-desk-2")
        model.openEdit(desk.id)
        model.updateForm { $0.note = "Ask about the refunds" }
        model.reviewEditorChange()
        try expect(model.confirmation?.options.map(\.choice) == [.justThisDay, .everyDayItRepeats], "repeating question")
        try await stConfirm(model, .justThisDay)
        let deskNow = standIn.rows.first { $0.id == desk.id }
        let copy = standIn.rows.first { $0.taskID == "demo-desk-2" && $0.repeats == .once }
        try expect(deskNow?.skipDates == [stToday] && deskNow?.note == "Use the blue cloths", "repeating row \(String(describing: deskNow))")
        try expect(copy?.onDate == stToday && copy?.note == "Ask about the refunds", "one-day copy \(String(describing: copy))")
        try expect(standIn.calls.contains(ShiftAdminRPC.override), "no override call")

        // Every day it repeats, on a task already ticked today.
        let unlock = try stRow(standIn, task: "demo-open-1")
        model.openOptions(taskID: "demo-open-1")
        try expect(model.editor?.original?.id == unlock.id && model.editorTaskText == "Unlock the front door and turn on the lights"
                   && model.editorFixedWhenLine == "Only the coordinator who opens sees it, because it is an opening task.", "options")
        model.updateForm { $0.atTime = "08:15" }
        model.reviewEditorChange()
        model.chooseApply(.justThisDay)
        try expect(model.confirmation?.note == ShiftAdmin.alreadyTickedLine, "already ticked note")
        try await stConfirm(model, .everyDayItRepeats)
        let unlockNow = standIn.rows.first { $0.id == unlock.id }
        try expect(unlockNow?.atTime == "08:15" && unlockNow?.skipDates == [], "every day it repeats \(String(describing: unlockNow))")
        try expect(standIn.writeBadges.count == standIn.writeCount && standIn.writeBadges.allSatisfy { $0 == ShiftTaskAdminDemo.editorTag },
                   "every write carries the badge")
        try expect(kiosk.count == 4, "kiosk refreshes \(kiosk.count)")
        await model.loadHistory()
        try expect(model.historyState == .loaded && model.historyRows.first?.sentence.hasPrefix("Paloma Reyes") == true,
                   "history \(model.historyRows.first?.sentence ?? "none")")
        return nil
    }

    // MARK: (st12) the model: remove and bring back

    static func stModelRemove() async throws -> String? {
        let (model, standIn, _) = await stModel()
        let close = try stRow(standIn, task: "demo-close-2")
        model.openEdit(close.id)
        model.removeFromEditor()
        try expect(model.confirmation?.sentence == "This applies to Monday, Dec 7 only." && model.confirmation?.options.isEmpty == true,
                   "remove one-day")
        try await stConfirm(model)
        try expect(!standIn.rows.contains { $0.id == close.id } && model.notice?.kind == .saved, "one-day row not removed")

        let unlock = try stRow(standIn, task: "demo-open-1")
        model.openEdit(unlock.id)
        model.removeFromEditor()
        try await stConfirm(model, .justThisDay)
        try expect(standIn.rows.first { $0.id == unlock.id }?.skipDates == [stToday], "skip for the day")
        try expect(model.libraryParts.flatMap(\.groups).flatMap(\.tasks).first { $0.id == "demo-open-1" }?.isSkipped == true,
                   "skipped line")

        let red = try stRow(standIn, task: "demo-red-1")
        model.undoSkip(taskID: "demo-red-1")
        try expect(model.confirmation?.sentence == "This brings it back for Monday, Dec 7 only.", "undo sentence")
        try await stConfirm(model)
        try expect(standIn.rows.first { $0.id == red.id }?.skipDates == [], "undo")

        await model.selectTab(.repeating)
        try expect(model.repeatingGroups.first?.label == "Every day", "groups \(model.repeatingGroups.map(\.label))")
        let item = model.repeatingGroups.flatMap(\.items).first { $0.id == unlock.id }
        try expect(item?.skips == [stToday], "Repeating tab skips \(String(describing: item?.skips))")
        model.bringBack(unlock.id, date: stToday)
        try await stConfirm(model)
        try expect(standIn.rows.first { $0.id == unlock.id }?.skipDates == [], "bring back")

        let gone = try stRow(standIn, task: "demo-gone")
        try expect(model.repeatingGroups.flatMap(\.items).first { $0.id == gone.id }?.gone == true, "gone task")
        model.removeGoneTask(gone.id)
        try expect(model.confirmation?.sentence == ShiftAdmin.everyDaySentence, "gone sentence")
        try await stConfirm(model)
        try expect(!standIn.rows.contains { $0.id == gone.id }, "gone task not removed")

        await model.selectTab(.byDay)
        model.openEdit(unlock.id)
        model.removeFromEditor()
        try await stConfirm(model, .justThisDay)
        model.removeEveryDay(taskID: "demo-open-1")
        try await stConfirm(model)
        try expect(!standIn.rows.contains { $0.id == unlock.id }, "remove every day")
        return nil
    }

    // MARK: (st13) the model: `changed` reopens the editor on the latest values

    static func stModelChanged() async throws -> String? {
        let (model, standIn, kiosk) = await stModel(mode: .conflict)
        guard let water = standIn.rows.first(where: { $0.text == "Refill the water station" }) else { throw Failure(why: "water") }
        model.openEdit(water.id)
        model.updateForm { $0.note = "Mine" }
        model.reviewEditorChange()
        let writes = standIn.writeCount
        try await stConfirm(model, .justThisDay)
        let latest = standIn.rows.first { $0.id == water.id }
        try expect(model.confirmation == nil && !model.holdsBadge, "confirmation still open")
        try expect(model.editor?.notice == ShiftAdmin.changedEditorLine && model.editor?.form.note == "Changed in the admin portal"
                   && model.editor?.original?.updatedAt == latest?.updatedAt, "editor not on the latest \(String(describing: model.editor))")
        try expect(latest?.note == "Changed in the admin portal" && standIn.writeCount == writes + 1 && kiosk.count == 0, "saved over it")

        // Made again, it saves on the new stamp.
        model.updateForm { $0.note = "Mine" }
        model.reviewEditorChange()
        try await stConfirm(model, .justThisDay)
        try expect(standIn.rows.first { $0.id == water.id }?.note == "Mine" && model.editor == nil, "second try")
        return nil
    }

    // MARK: (st14) the model: a dropped connection

    static func stModelDropped() async throws -> String? {
        let (model, standIn, kiosk) = await stModel()
        let rows = standIn.rows.count
        standIn.dropConnectionAtWrite = standIn.writeCount + 1
        model.openAddOwnTask()
        model.updateForm { $0.text = "Dust the shelves" }
        model.reviewEditorChange()
        try await stConfirm(model, .justThisDay)
        try expect(standIn.rows.count == rows && standIn.writeCount == 1, "retried or saved: \(standIn.writeCount)")
        try expect(model.notice == ShiftTaskAdminModel.Notice(kind: .problem, text: ShiftAdmin.droppedLine) && model.editor == nil
                   && model.confirmation == nil && !model.holdsBadge && kiosk.count == 0, "dropped notice")

        standIn.isOffline = true
        await model.refresh()
        try expect(model.readOnlyLine == ShiftAdmin.offlineLine(asOf: model.lastLoadedAt) && !model.canEdit, "offline line")
        model.openAddOwnTask()
        try expect(model.editor == nil, "editing offline")
        return nil
    }

    // MARK: (st15) the model: a partial "All"

    private static let stBigGroup = ShiftLibraryGroup(groupID: "st-blue", title: "Blue room", part: "cleaning",
                                                      tasks: (1...6).map { ShiftLibraryTask(id: "st-blue-\($0)", text: "Blue task \($0)") },
                                                      position: 4)

    static func stModelPartial() async throws -> String? {
        let (model, standIn, kiosk) = await stModel { $0.groups.append(stBigGroup) }
        model.setGroup(stBigGroup.id, on: true)
        try expect(model.waitingCount == 6 && model.waitingLine == "6 changes not saved yet", "marks \(model.waitingCount)")
        let group = model.libraryParts.flatMap(\.groups).first { $0.id == stBigGroup.id }
        try expect(group?.countLine == "6 of 6" && group?.canAll == false && group?.canNone == true, "group row \(String(describing: group))")
        standIn.dropConnectionAtWrite = standIn.writeCount + 4
        model.reviewWaitingChanges()
        try expect(model.confirmation?.summary.first == "Assign 6 tasks from Blue room", "summary")
        try await stConfirm(model, .justThisDay)
        // The call that dropped may have been saved too: "at least".
        try expect(model.notice?.text == "At least 3 of 6 changes were saved before the connection dropped. The list shows what was saved.",
                   "partial \(model.notice?.text ?? "none")")
        try expect(standIn.rows.filter { $0.taskID?.hasPrefix("st-blue") == true }.count == 3 && model.waitingCount == 0
                   && kiosk.count == 1, "rows or marks")

        // The badge taken off the list partway.
        model.setGroup(stBigGroup.id, on: true)
        try expect(model.waitingCount == 3, "remaining marks \(model.waitingCount)")
        standIn.removeBadgeAtWrite = standIn.writeCount + 2
        model.reviewWaitingChanges()
        try await stConfirm(model, .everyDay)
        try expect(model.notice?.text == "1 of 3 tasks were assigned before this badge was taken off the list. The list shows what was saved.",
                   "partial badge \(model.notice?.text ?? "none")")
        try expect(!model.holdsBadge && model.confirmation == nil, "badge kept")
        return nil
    }

    // MARK: (st16) the model: the badge step

    static func stModelBadge() async throws -> String? {
        let (model, standIn, _) = await stModel()
        model.openAddOwnTask()
        model.updateForm { $0.text = "Check the first aid kit" }
        model.reviewEditorChange()
        model.chooseApply(.justThisDay)
        model.saveChange()
        let writes = standIn.writeCount
        await model.badgeScanned("   \n")
        try expect(model.confirmation?.step == .waitingForScan(problem: nil) && standIn.calls.last != ShiftAdminRPC.editorCheck,
                   "an empty read was not ignored")

        // Not an editor at the scan: nothing written, the step stays up.
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        try expect(model.confirmation?.step == .waitingForScan(problem: ShiftAdmin.notEditorLine), "not-editor at the scan")
        try expect(standIn.writeCount == writes && !model.holdsBadge && model.editor != nil, "wrote at the scan")

        // Taken off the list between the scan and the save: nothing
        // written, the step stays up, another badge saves.
        standIn.removeBadgeAtWrite = standIn.writeCount + 1
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(model.confirmation?.step == .waitingForScan(problem: ShiftAdmin.notEditorLine), "not-editor at the save")
        try expect(!standIn.rows.contains { $0.text == "Check the first aid kit" } && !model.holdsBadge, "wrote at the save")
        await model.badgeScanned(ShiftTaskAdminDemo.secondEditorTag)
        try expect(model.notice?.text == "Saved as Iris Montoya. The admin portal shows it too." && !model.holdsBadge, "second editor")
        try expect(standIn.rows.first { $0.text == "Check the first aid kit" }?.updatedByName == ShiftTaskAdminDemo.secondEditorName,
                   "saved as")

        // Go back and close clear the step; nothing is held.
        let unlock = try stRow(standIn, task: "demo-open-1")
        model.openEdit(unlock.id)
        model.removeFromEditor()
        model.chooseApply(.justThisDay)
        model.saveChange()
        model.goBack()
        try expect(model.confirmation?.step == .review && !model.holdsBadge, "go back")
        model.closeConfirmation()
        try expect(model.confirmation == nil && model.editor != nil && !model.holdsBadge, "closed")
        model.closeEditor()

        // No connection at the scan.
        model.openEdit(unlock.id)
        model.removeFromEditor()
        try await stConfirm(model, .justThisDay, tag: ShiftTaskAdminDemo.secondEditorTag)
        try expect(standIn.rows.first { $0.id == unlock.id }?.skipDates == [stToday], "saved")
        model.openAddOwnTask()
        model.updateForm { $0.text = "Offline task" }
        model.reviewEditorChange()
        model.chooseApply(.justThisDay)
        model.saveChange()
        standIn.isOffline = true
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(model.confirmation?.step == .waitingForScan(problem: ShiftAdmin.badgeNoConnectionLine), "offline scan")
        standIn.isOffline = false
        try expect(standIn.writeBadges.allSatisfy { !$0.isEmpty }, "a write without a badge")
        return nil
    }

    // MARK: (st17) the model: past days offer no edits

    static func stModelPastDay() async throws -> String? {
        let (model, standIn, _) = await stModel()
        await model.selectDay("2026-12-06")
        try expect(model.selectedDate == "2026-12-06" && model.weekDates.first == "2026-11-30" && model.isDayLoaded, "moved")
        try expect(model.isPastDay && !model.canEditDay && model.canEdit, "past day editable")
        try expect(model.progressLine.hasSuffix("were done") || model.dayItems.isEmpty, "progress \(model.progressLine)")
        model.openAddOwnTask()
        model.toggleTask("demo-open-2")
        if let first = model.dayItems.first { model.openEdit(first.key) }
        try expect(model.editor == nil && model.waitingCount == 0, "edits on a past day")
        let rows = model.libraryParts.flatMap(\.groups)
        try expect(rows.allSatisfy { !$0.canAll && !$0.canNone } && rows.flatMap(\.tasks).allSatisfy { !$0.showsOptions },
                   "library controls on a past day")
        await model.backToThisWeek()
        try expect(model.selectedDate == stToday && model.canEditDay && model.isThisWeek, "back to this week")
        await model.nextWeek()
        try expect(model.selectedDate == "2026-12-14" && model.weekLabel == "Dec 14 to 20", "next keeps the weekday")
        await model.previousWeek()
        try expect(model.selectedDate == stToday && standIn.calls.filter { $0 == ShiftAdminRPC.list }.count == 5, "previous")
        return nil
    }

    // MARK: (st18) the model: cannot edit states and the refresh rules

    static func stModelStates() async throws -> String? {
        var (model, standIn, _) = await stModel(mode: .notready)
        try expect(model.screen == .message(ShiftAdmin.notSwitchedOnLine, .tryAgain), "not ready \(model.screen)")
        let plan = ShiftPlan(today: stToday, assigned: [], day: [], runs: [], fetchedAt: stNow)
        (model, _, _) = await stModel(mode: .notready, cached: plan)
        try expect(model.screen == .cachedPlan(plan) && model.readOnlyLine == ShiftAdmin.notSwitchedOnLine, "not ready with a plan")

        (model, standIn, _) = await stModel(mode: .offline)
        try expect(model.screen == .list && model.canEdit, "offline first load")
        await model.refresh()
        try expect(model.screen == .list && model.readOnlyLine == ShiftAdmin.offlineLine(asOf: model.lastLoadedAt)
                   && !model.canEdit, "offline after load \(String(describing: model.readOnlyLine))")
        (model, standIn, _) = await stModel { $0.isOffline = true }
        try expect(model.screen == .message(ShiftAdmin.noConnectionLine, .tryAgain), "offline, nothing loaded \(model.screen)")
        (model, standIn, _) = await stModel(cached: plan) { $0.isOffline = true }
        try expect(model.screen == .cachedPlan(plan) && model.readOnlyLine == ShiftAdmin.cachedPlanLine, "offline with a plan")
        standIn.isOffline = false
        await model.connectionRestored()
        try expect(model.screen == .list && model.readOnlyLine == nil && model.canEdit, "back online")

        let failures: [(ShiftAdminError, ShiftTaskAdminModel.Screen)] = [
            (.notConfigured, .message(ShiftAdmin.needsCloudSyncLine, .openCloudSync)),
            (.refused(.forbidden, latest: nil), .message(ShiftAdmin.forbiddenLine, nil)),
            (.refused(.noManual, latest: nil), .message(ShiftAdmin.noManualLine, nil)),
            (.unexpected(status: 500), .message(ShiftAdmin.couldNotLoadLine, .tryAgain)),
        ]
        for (error, want) in failures {
            let failing = ShiftTaskAdminModel(backend: ShiftAdminFailingBackend(error), now: { stNow })
            await failing.start()
            failing.stop()
            try expect(failing.screen == want, "\(error) shows \(failing.screen)")
        }
        let suite = "lsp.selftest.st-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let inert = SupabaseAPI(transport: FakeSupabaseServer(), credentials: CredentialStore(keychain: nil, defaultsSuite: suite))
        let live = ShiftTaskAdminModel(backend: ShiftTaskAdminLiveBackend(api: inert, isConfigured: { false }), now: { stNow })
        await live.start()
        try expect(live.isRefreshTimerRunning, "timer not started")
        live.stop()
        try expect(!live.isRefreshTimerRunning && live.screen == .message(ShiftAdmin.needsCloudSyncLine, .openCloudSync),
                   "live not configured \(live.screen)")

        // No background read while a sheet is up.
        (model, standIn, _) = await stModel()
        let lists = standIn.calls.filter { $0 == ShiftAdminRPC.list }.count
        model.openAddOwnTask()
        await model.refreshIfIdle()
        await model.appBecameActive()
        try expect(standIn.calls.filter { $0 == ShiftAdminRPC.list }.count == lists, "read while the editor was up")
        model.closeEditor()
        await model.refreshIfIdle()
        try expect(standIn.calls.filter { $0 == ShiftAdminRPC.list }.count == lists + 1, "no read when idle")

        let test = ShiftTaskAdminModel(backend: ShiftTaskAdminStandIn(slug: "studio-dev", now: { stNow }), isDemo: true, now: { stNow })
        try expect(test.bannerLines == [ShiftAdmin.demoLine, "You are editing test assignments (studio-dev), not the real ones."],
                   "banners \(test.bannerLines)")
        return nil
    }

    // MARK: (st19) the model: the remove pre-check

    static func stModelRemoveCheck() async throws -> String? {
        let (model, standIn, _) = await stModel()
        let close = try stRow(standIn, task: "demo-close-2")
        model.openEdit(close.id)
        model.removeFromEditor()
        model.saveChange()
        standIn.portalEdit(close.id, note: "Edited in the portal")
        let writes = standIn.writeCount
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(standIn.writeCount == writes && standIn.rows.contains { $0.id == close.id }, "removed a changed row")
        try expect(model.editor?.notice == ShiftAdmin.changedEditorLine && model.editor?.form.note == "Edited in the portal"
                   && model.confirmation == nil && !model.holdsBadge, "editor not reopened")
        model.closeEditor()

        await model.selectTab(.repeating)
        let gone = try stRow(standIn, task: "demo-gone")
        model.removeGoneTask(gone.id)
        model.saveChange()
        standIn.portalEdit(gone.id, note: "Still wanted")
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(standIn.rows.contains { $0.id == gone.id } && model.notice?.text == ShiftAdmin.changedOneTapLine,
                   "one-tap changed \(model.notice?.text ?? "none")")
        return nil
    }

    // MARK: (st20) the model: waiting ticks

    static func stModelTicks() async throws -> String? {
        let (model, standIn, _) = await stModel()
        model.toggleTask("demo-open-2")
        model.toggleTask("demo-open-1")
        try expect(model.waitingLine == "2 changes not saved yet" && model.isChecked("demo-open-2") && !model.isChecked("demo-open-1"),
                   "marks")
        model.toggleTask("demo-open-2")
        model.toggleTask("demo-open-2")
        try expect(model.waitingCount == 2, "untick and tick again")
        let row = model.libraryParts.flatMap(\.groups).flatMap(\.tasks).first { $0.id == "demo-open-1" }
        try expect(row?.mark == .remove && row?.isChecked == false && row?.showsOptions == false, "marked row \(String(describing: row))")

        await model.selectDay("2026-12-08")
        try expect(model.discardPrompt == "Discard 2 changes that are not saved?" && model.selectedDate == stToday, "prompt")
        model.keepWaitingChanges()
        try expect(model.discardPrompt == nil && model.waitingCount == 2, "kept")

        let unlock = try stRow(standIn, task: "demo-open-1")
        standIn.portalEdit(unlock.id, note: "Portal")
        await model.refreshIfIdle()
        try expect(model.waitingCount == 1 && model.notice?.text == ShiftAdmin.droppedMarksLine(1), "dropped mark \(model.waitingCount)")

        model.reviewWaitingChanges()
        try expect(model.confirmation?.summary == ["Add Start the check-in iPad and the speakers"]
                   && model.confirmation?.options.map(\.label) == ["Just Monday, Dec 7", "Every day"], "review")
        try await stConfirm(model, .everyDay)
        let added = try stRow(standIn, task: "demo-open-2")
        try expect(added.repeats == .daily && added.startsOn == nil && model.waitingCount == 0, "every day \(added)")

        model.toggleTask("demo-close-1")
        await model.selectDay("2026-12-08")
        await model.confirmDiscard()
        try expect(model.selectedDate == "2026-12-08" && model.waitingCount == 0 && model.discardPrompt == nil, "discard and move")
        return nil
    }

    // MARK: (st21) the demo content

    static func stDemoContent() async throws -> String? {
        let standIn = ShiftTaskAdminDemo.makeStandIn(mode: .basic, now: { stNow })
        let rows = standIn.rows
        let tasks = standIn.groups.flatMap(\.tasks)
        try expect(tasks.count == 12 && Set(standIn.groups.map(\.part)).count == 4
                   && standIn.groups.contains { $0.part == "cleaning" && !$0.title.isEmpty }, "library")
        try expect(rows.count == 9 && Set(rows.map(\.repeats)) == [.once, .daily, .weekly], "rows \(rows.count)")
        try expect(rows.contains { $0.atTime != nil } && rows.contains { $0.note != nil } && rows.contains { $0.employeeID != nil }
                   && rows.contains { $0.taskID == "demo-close-2" } && rows.contains { $0.skipDates.contains(stToday) }
                   && rows.contains { $0.taskID != nil && ShiftLibraryIndex(standIn.groups)[$0.taskID!] == nil }, "row kinds")
        try expect(standIn.done[stToday]?.count == 3 && !standIn.log.isEmpty, "done and log")
        try expect(standIn.editors.count == 2 && standIn.editors[ShiftTaskAdminDemo.otherTag] == nil
                   && Set(standIn.editors.values.map(\.name)) == [ShiftTaskAdminDemo.editorName, ShiftTaskAdminDemo.secondEditorName],
                   "editors")
        try expect(ShiftTaskAdminDemo.Mode.allCases.map(\.rawValue) == ["basic", "conflict", "offline", "notready"], "modes")
        try expect(ShiftTaskAdminDemo.makeStandIn(mode: .conflict).answerChangedNext, "conflict mode")
        return nil
    }
}

/// The stand-in with hooks for the self-test: an error for `editor_check`
/// or the writes, a gate that holds list reads (read first, answered on
/// release), and a held "Show older" page.
final class ShiftAdminHookedBackend: ShiftTaskAdminBackend {
    let inner: ShiftTaskAdminStandIn
    var checkError: ShiftAdminError?
    var writeError: ShiftAdminError?
    var holdLists = false
    var olderPage: [ShiftHistoryEntry]?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ inner: ShiftTaskAdminStandIn) { self.inner = inner }

    var slug: String { inner.slug }

    func release() {
        let held = waiters
        waiters = []
        for waiter in held { waiter.resume() }
    }

    private func hold() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    func list(from: String, to: String) async throws -> ShiftAssignList {
        let result: Result<ShiftAssignList, any Error>
        do { result = .success(try await inner.list(from: from, to: to)) } catch { result = .failure(error) }
        if holdLists { await hold() }
        return try result.get()
    }

    func library() async throws -> [ShiftLibraryGroup] { try await inner.library() }

    func history(limit: Int, before: Int64?) async throws -> [ShiftHistoryEntry] {
        if before != nil, let olderPage {
            await hold()
            return olderPage
        }
        return try await inner.history(limit: limit, before: before)
    }

    func checkEditor(badge: String) async throws -> ShiftEditorIdentity {
        if let checkError { throw checkError }
        return try await inner.checkEditor(badge: badge)
    }

    func save(_ assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? {
        if let writeError { throw writeError }
        return try await inner.save(assignment, badge: badge)
    }

    func delete(id: String, badge: String) async throws {
        if let writeError { throw writeError }
        try await inner.delete(id: id, badge: badge)
    }

    func skip(id: String, date: String, skip: Bool, badge: String) async throws -> ShiftAssignment? {
        if let writeError { throw writeError }
        return try await inner.skip(id: id, date: date, skip: skip, badge: badge)
    }

    func override(id: String, date: String, assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? {
        if let writeError { throw writeError }
        return try await inner.override(id: id, date: date, assignment: assignment, badge: badge)
    }
}

extension SyncSelfTest {
    private final class STClock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// The model on the hooked stand-in, loaded, with its timer stopped.
    private static func stHookedModel(now: (() -> Date)? = nil) async -> (ShiftTaskAdminModel, ShiftAdminHookedBackend) {
        let now = now ?? { stNow }
        let hooked = ShiftAdminHookedBackend(ShiftTaskAdminDemo.makeStandIn(mode: .basic, now: { stNow }))
        let model = ShiftTaskAdminModel(backend: hooked, now: now)
        await model.start()
        model.stop()
        return (model, hooked)
    }

    /// Opens the editor for a new task, reviews it for just this day and
    /// opens the badge step.
    private static func stOpenAddConfirmation(_ model: ShiftTaskAdminModel, text: String) throws {
        model.openAddOwnTask()
        model.updateForm { $0.text = text }
        model.reviewEditorChange()
        model.chooseApply(.justThisDay)
        model.saveChange()
        try expect(model.confirmation?.step == .waitingForScan(problem: nil), "no badge step")
    }

    // MARK: (st22) a write goes out once

    static func stWritesSentOnce() async throws -> String? {
        let h = await signedInHarness()
        defer { h.cleanup() }
        let backend = ShiftTaskAdminLiveBackend(api: h.engine.api, isConfigured: { true })
        let payload: [String: ShiftJSON] = ["text": .string("Mop"), "repeat": .string("daily")]
        let writes: [(String, () async throws -> Void)] = [
            (ShiftAdminRPC.save, { _ = try await backend.save(payload, badge: "1") }),
            (ShiftAdminRPC.delete, { try await backend.delete(id: "x1", badge: "1") }),
            (ShiftAdminRPC.skip, { _ = try await backend.skip(id: "x1", date: stToday, skip: true, badge: "1") }),
            (ShiftAdminRPC.override, { _ = try await backend.override(id: "x1", date: stToday, assignment: payload, badge: "1") }),
        ]
        // A 502 can come after Postgres committed: never sent again.
        for (function, write) in writes {
            h.server.answerRPC(function, status: 502, body: #"{"message":"bad gateway"}"#)
            let error = await stError(write)
            try expect(error == .cannotTellIfSaved, "\(function) 502 \(String(describing: error))")
            try expect(posts(h, function) == 1, "\(function) sent \(posts(h, function)) times")
        }
        // A 429 was not processed: once, and "nothing was saved".
        h.server.answerRPC(ShiftAdminRPC.save, status: 429, body: #"{"message":"slow down"}"#)
        var error = await stError { _ = try await backend.save(payload, badge: "1") }
        try expect(error == .unexpected(status: 429) && posts(h, ShiftAdminRPC.save) == 2, "429 \(String(describing: error))")
        try expect(ShiftAdmin.busySaveLine.contains("nothing was saved"), "429 line")

        // A 2xx answer a write cannot read may still have saved.
        h.server.answerRPC(ShiftAdminRPC.save, body: "<html>proxy</html>")
        error = await stError { _ = try await backend.save(payload, badge: "1") }
        try expect(error == .cannotTellIfSaved, "unreadable write \(String(describing: error))")
        h.server.answerRPC(ShiftAdminRPC.delete, body: #"{"nope":1}"#)
        error = await stError { try await backend.delete(id: "x1", badge: "1") }
        try expect(error == .cannotTellIfSaved, "unreadable delete \(String(describing: error))")
        h.server.answerRPC(ShiftAdminRPC.list, body: "<html>proxy</html>")
        error = await stError { _ = try await backend.list(from: stToday, to: stToday) }
        try expect(error == .unexpected(status: 200), "unreadable read \(String(describing: error))")

        // Reads keep the retry.
        h.server.answerRPC(ShiftAdminRPC.list, status: 503, body: "{}")
        h.server.answerRPC(ShiftAdminRPC.list, status: 503, body: "{}")
        h.server.answerRPC(ShiftAdminRPC.list, body: #"{"ok":true,"today":"2026-12-07","assignments":[],"days":{},"coordinators":[]}"#)
        let before = posts(h, ShiftAdminRPC.list)
        error = await stError { _ = try await backend.list(from: stToday, to: stToday) }
        try expect(error == nil && posts(h, ShiftAdminRPC.list) == before + 3, "read not retried \(String(describing: error))")
        return nil
    }

    // MARK: (st23) Discard moves, whatever the alert does next

    static func stModelDiscardMoves() async throws -> String? {
        let (model, _, _) = await stModel()
        // The alert's dismissal calls Keep right after Discard.
        model.toggleTask("demo-close-1")
        await model.nextWeek()
        try expect(model.discardPrompt != nil && model.selectedDate == stToday, "no prompt")
        let needsRead = model.discardNow()
        model.keepWaitingChanges()
        try expect(needsRead && model.selectedDate == "2026-12-14" && model.waitingCount == 0 && model.discardPrompt == nil,
                   "next week \(model.selectedDate)")
        await model.loadShownWeek()
        try expect(model.isDayLoaded && model.weekLabel == "Dec 14 to 20", "next week not read")

        model.toggleTask("demo-close-1")
        await model.backToThisWeek()
        try expect(model.discardPrompt != nil && model.selectedDate == "2026-12-14", "no prompt for this week")
        if model.discardNow() { model.keepWaitingChanges(); await model.loadShownWeek() } else { model.keepWaitingChanges() }
        try expect(model.selectedDate == stToday && model.isDayLoaded && model.isThisWeek && model.waitingCount == 0, "back to this week")

        model.toggleTask("demo-close-1")
        await model.selectDay("2026-12-08")
        try expect(!model.discardNow() && model.selectedDate == "2026-12-08" && model.waitingCount == 0, "a day in the week")
        model.keepWaitingChanges()
        try expect(model.selectedDate == "2026-12-08", "keep undid the move")
        return nil
    }

    // MARK: (st24) "not switched on yet" stays until Refresh

    static func stModelNotSwitchedOnStays() async throws -> String? {
        let (model, hooked) = await stHookedModel()
        hooked.checkError = .notSwitchedOn
        try stOpenAddConfirmation(model, text: "Wipe the bench")
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(model.readOnlyLine == ShiftAdmin.notSwitchedOnLine && !model.canEdit && model.editor == nil, "at the scan")
        await model.refreshIfIdle()
        await model.appBecameActive()
        try expect(model.readOnlyLine == ShiftAdmin.notSwitchedOnLine && !model.canEdit, "a list read cleared it")
        await model.refresh()
        try expect(model.readOnlyLine == nil && model.canEdit, "Refresh did not let the lead try again")

        hooked.checkError = nil
        hooked.writeError = .notSwitchedOn
        try stOpenAddConfirmation(model, text: "Wipe the bench")
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(model.readOnlyLine == ShiftAdmin.notSwitchedOnLine && !model.canEdit, "at the save")
        await model.refreshIfIdle()
        try expect(model.readOnlyLine == ShiftAdmin.notSwitchedOnLine, "the after-save or timer read cleared it")
        await model.tryAgain()
        try expect(model.readOnlyLine == nil && model.canEdit, "Try again did not clear it")
        return nil
    }

    // MARK: (st25) Recent changes is not read on the timer

    static func stModelHistoryReads() async throws -> String? {
        let (model, hooked) = await stHookedModel()
        let reads = { hooked.inner.calls.filter { $0 == ShiftAdminRPC.history }.count }
        await model.selectTab(.recentChanges)
        try expect(reads() == 1 && model.historyState == .loaded && !model.historyEntries.isEmpty, "tab opened \(reads())")
        await model.refreshIfIdle()
        await model.appBecameActive()
        await model.connectionRestored()
        try expect(reads() == 1, "read on the timer \(reads())")
        await model.refresh()
        try expect(reads() == 2, "Refresh \(reads())")

        // "Show older" on its way when the newest page is read again: the
        // older page no longer joins on.
        let fresh = model.historyEntries
        hooked.olderPage = [ShiftHistoryEntry(id: -5, at: "2026-12-01T16:00:00Z", by: "Ana Rivera", via: "web",
                                              action: "added", title: "Old", dates: [])]
        let older = Task { await model.showOlderHistory() }
        try await Task.sleep(for: .milliseconds(50))
        await model.loadHistory()
        hooked.release()
        await older.value
        try expect(model.historyEntries == fresh && !model.isLoadingOlderHistory, "older page joined a reloaded list")
        return nil
    }

    // MARK: (st26) a read that comes back under a sheet changes nothing

    static func stModelReadWaitsForSheet() async throws -> String? {
        let (model, hooked) = await stHookedModel()
        guard let water = hooked.inner.rows.first(where: { $0.text == "Refill the water station" }) else { throw Failure(why: "water") }
        let seen = model.list?.row(water.id)?.note
        hooked.inner.portalEdit(water.id, note: "Portal note")
        hooked.holdLists = true
        var read = Task { await model.refreshIfIdle() }
        try await Task.sleep(for: .milliseconds(50))
        model.openEdit(water.id)
        hooked.holdLists = false
        hooked.release()
        await read.value
        try expect(model.list?.row(water.id)?.note == seen && model.editor?.original?.note == seen, "list replaced under the editor")
        model.closeEditor()
        await model.refreshIfIdle()
        try expect(model.list?.row(water.id)?.note == "Portal note", "the next read did not catch up")

        // An offline answer under a sheet does not make it read only.
        hooked.inner.isOffline = true
        hooked.holdLists = true
        read = Task { await model.refreshIfIdle() }
        try await Task.sleep(for: .milliseconds(50))
        model.openAddOwnTask()
        hooked.holdLists = false
        hooked.release()
        await read.value
        try expect(model.readOnlyLine == nil && model.canEdit, "read-only line set under the editor")
        hooked.inner.isOffline = false
        model.closeEditor()
        return nil
    }

    // MARK: (st27) a badge left on the reader

    static func stModelRepeatScan() async throws -> String? {
        let clock = STClock(stNow)
        let (model, hooked) = await stHookedModel(now: { clock.now })
        let checks = { hooked.inner.calls.filter { $0 == ShiftAdminRPC.editorCheck }.count }
        try stOpenAddConfirmation(model, text: "Water the plants")
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        try expect(checks() == 1 && model.confirmation?.step == .waitingForScan(problem: ShiftAdmin.notEditorLine), "refused")
        clock.now += 1
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        clock.now += 2.5
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        try expect(checks() == 1, "a repeat called editor_check \(checks())")
        clock.now += ShiftTaskAdminModel.repeatScanQuiet + 0.5
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        try expect(checks() == 2, "a later read was ignored \(checks())")
        await model.badgeScanned(ShiftTaskAdminDemo.editorTag)
        try expect(checks() == 3 && model.confirmation == nil && model.notice?.kind == .saved, "another badge")

        // The refused tag goes with the confirmation.
        try stOpenAddConfirmation(model, text: "Water the ferns")
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        try expect(checks() == 4, "refused tag kept past its confirmation \(checks())")
        model.closeConfirmation()
        model.closeEditor()
        try stOpenAddConfirmation(model, text: "Water the ferns")
        await model.badgeScanned(ShiftTaskAdminDemo.otherTag)
        try expect(checks() == 5 && !model.holdsBadge, "closed confirmation kept the tag \(checks())")
        return nil
    }

    // MARK: (st28) characters as Postgres counts them

    static func stCharLength() async throws -> String? {
        let thumb = "\u{1F44D}\u{1F3FD}"
        try expect(thumb.count == 1 && ShiftAdmin.charLength(thumb) == 2, "a skin-tone emoji")
        var form = ShiftAdmin.newForm(date: stToday)
        form.text = String(repeating: thumb, count: 100)
        try expect(ShiftAdmin.formProblems(form).text == nil, "200 code points refused")
        form.text = String(repeating: thumb, count: 101)
        try expect(ShiftAdmin.formProblems(form).text == "Keep the task under 200 characters. It has 202.",
                   "text \(ShiftAdmin.formProblems(form).text ?? "none")")
        form.text = "Mop"
        form.note = String(repeating: "e\u{301}", count: 41)
        try expect(ShiftAdmin.formProblems(form).note == "Keep the note to 80 characters. It has 82.",
                   "note \(ShiftAdmin.formProblems(form).note ?? "none")")

        let standIn = ShiftTaskAdminStandIn(now: { stNow })
        let tag = ShiftTaskAdminDemo.editorTag
        let ok = await stError { _ = try await standIn.save(["text": .string(String(repeating: thumb, count: 100)), "repeat": .string("daily")], badge: tag) }
        try expect(ok == nil, "stand-in refused 200 code points \(String(describing: ok))")
        let long = await stError { _ = try await standIn.save(["text": .string(String(repeating: thumb, count: 101)), "repeat": .string("daily")], badge: tag) }
        try expect(long == .refused(.badAssignment, latest: nil), "stand-in text \(String(describing: long))")
        let note = await stError {
            _ = try await standIn.save(["text": .string("Mop"), "repeat": .string("daily"), "note": .string(String(repeating: "e\u{301}", count: 41))], badge: tag)
        }
        try expect(note == .refused(.badAssignment, latest: nil), "stand-in note \(String(describing: note))")
        return nil
    }

    // MARK: (st29) leaving the section asks first

    static func stModelLeaveAsks() async throws -> String? {
        let (model, _, _) = await stModel()
        let left = STCounter()
        let leaveGuard = AdminLeaveGuard.shared
        leaveGuard.attach(model)
        defer { leaveGuard.detach(model) }
        leaveGuard.leave { left.count += 1 }
        try expect(left.count == 1 && model.discardPrompt == nil, "asked with nothing waiting")

        model.toggleTask("demo-open-2")
        leaveGuard.leave { left.count += 1 }
        try expect(left.count == 1 && model.discardPrompt == "Discard 1 change that is not saved?", "did not ask")
        model.keepWaitingChanges()
        try expect(left.count == 1 && model.waitingCount == 1, "Keep them left or dropped")
        leaveGuard.leave(asks: false) { left.count += 1 }
        try expect(left.count == 2 && model.discardPrompt == nil && model.waitingCount == 1, "the section already shown")

        leaveGuard.leave { left.count += 1 }
        model.discardNow()
        model.keepWaitingChanges()
        try expect(left.count == 3 && model.waitingCount == 0, "Discard did not leave \(left.count)")
        leaveGuard.detach(model)
        leaveGuard.leave { left.count += 1 }
        try expect(left.count == 4, "no section attached")
        return nil
    }
}
#endif
