import Foundation

// MARK: - Errors

nonisolated enum SupabaseError: Error, Sendable {
    /// No device password has been entered yet — not a failure, just "off".
    case notConfigured
    case invalidURL
    /// The request never got an HTTP answer (offline, DNS, timeout,
    /// cancelled). Treated as "offline", never as a credential problem.
    case transport(String)
    case unauthorized
    /// Signed in fine, but the account isn't allowed to touch the
    /// `timeclock_*` tables. Kept separate from `.unauthorized` so the admin
    /// screen stops telling people to re-check a password that is correct.
    case forbidden
    case http(status: Int, body: String)
    case decoding(String)

    var message: String {
        switch self {
        case .notConfigured:
            return "Cloud sync isn't set up on this iPad yet."
        case .invalidURL:
            return "Could not build a valid Supabase URL."
        case .transport(let detail):
            return "Network error: \(detail)"
        case .unauthorized:
            return "Sign-in was rejected. Check the kiosk email and password."
        case .forbidden:
            return "Signed in, but this account doesn't have the Time Clock module granted. Ask an admin to give it access to the timeclock tables."
        case .http(let status, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Server error \(status)." : "Server error \(status): \(trimmed)"
        case .decoding(let detail):
            return "Unexpected server response: \(detail)"
        }
    }

    var isTransport: Bool {
        if case .transport = self { return true }
        return false
    }

    var isAuth: Bool {
        switch self {
        case .unauthorized, .forbidden, .notConfigured: return true
        default: return false
        }
    }

    var httpStatus: Int? {
        if case .http(let status, _) = self { return status }
        return nil
    }

    var httpBody: String {
        if case .http(_, let body) = self { return body }
        return message
    }

    /// True when the server rejected the *content* of a write — the case
    /// where bisecting the batch can isolate the offending row(s). Route or
    /// schema problems (`PGRST204` unknown column, `PGRST205` unknown table,
    /// a 404 route) are systemic: every row would be "bad", so they fail
    /// the stage instead of quarantining the whole queue.
    var isRowLevelRejection: Bool {
        guard case .http(let status, let body) = self else { return false }
        guard [400, 409, 413, 422].contains(status) else { return false }
        return !body.contains("PGRST204") && !body.contains("PGRST205")
    }
}

extension SupabaseError: LocalizedError {
    nonisolated var errorDescription: String? { message }
}

// MARK: - Timestamp parsing

/// Tolerant ISO-8601 handling for values coming out of PostgREST.
///
/// Postgres hands back `timestamptz` with a variable number of fractional
/// digits (`…:56+00:00`, `…:56.12+00:00`, `…:56.123456+00:00`) and plain
/// `date` columns with no time at all. `ISO8601DateFormatter` is strict
/// about exactly-three fractional digits, so anything unusual is normalized
/// before the second attempt rather than being dropped on the floor.
nonisolated enum SupabaseDate {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// `date`-typed columns (`starts_on` / `ends_on`) arrive as bare
    /// calendar days. They describe studio days, so they're anchored to the
    /// device's time zone rather than UTC.
    private static let dayOnly: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func parse(_ raw: String) -> Date? {
        if let date = fractional.date(from: raw) { return date }
        if let date = plain.date(from: raw) { return date }
        if let normalized = normalizingFraction(raw) {
            if let date = fractional.date(from: normalized) { return date }
            if let date = plain.date(from: normalized) { return date }
        }
        if raw.count == 10, let date = dayOnly.date(from: raw) { return date }
        return nil
    }

    /// Outbound format. Always emits fractional seconds + `Z` so the value
    /// round-trips through `timestamptz` without ambiguity.
    static func string(from date: Date) -> String {
        fractional.string(from: date)
    }

    /// Full-precision (microsecond) value of a Postgres timestamp string.
    ///
    /// `Date` + `ISO8601DateFormatter` only keep milliseconds; Postgres
    /// keeps microseconds. The pull cursor is compared and echoed back at
    /// full precision — a millisecond-truncated cursor would make every row
    /// in that millisecond "newer than the cursor" again and page forever.
    static func microseconds(_ raw: String) -> Int64? {
        let head: String
        var fractionDigits = ""
        var tail = ""
        if let dot = raw.firstIndex(of: ".") {
            head = String(raw[raw.startIndex..<dot])
            var end = raw.index(after: dot)
            while end < raw.endIndex, raw[end].isNumber { end = raw.index(after: end) }
            fractionDigits = String(raw[raw.index(after: dot)..<end])
            tail = String(raw[end...])
        } else {
            head = raw
        }
        guard let whole = plain.date(from: head + tail) ?? parse(head + tail) else { return nil }
        var micros = String(fractionDigits.prefix(6))
        while micros.count < 6 { micros += "0" }
        return Int64(whole.timeIntervalSince1970.rounded()) * 1_000_000 + (Int64(micros) ?? 0)
    }

    /// Rewrites the fractional-seconds run to exactly three digits (or
    /// removes an empty `.`), leaving the date and time-zone parts alone.
    /// Returns nil when there is nothing to fix.
    private static func normalizingFraction(_ raw: String) -> String? {
        guard let dot = raw.firstIndex(of: ".") else { return nil }
        var end = raw.index(after: dot)
        while end < raw.endIndex, raw[end].isNumber {
            end = raw.index(after: end)
        }
        let digits = raw[raw.index(after: dot)..<end]
        guard digits.count != 3 else { return nil }

        let head = String(raw[raw.startIndex..<dot])
        let tail = String(raw[end...])
        guard !digits.isEmpty else { return head + tail }

        var fraction = String(digits.prefix(3))
        while fraction.count < 3 { fraction += "0" }
        return head + "." + fraction + tail
    }
}

// MARK: - Lenient decoding

/// Wrapper that turns "one bad row" into "one skipped row" instead of a
/// failed sync. A schema change made in the portal must never be able to
/// wedge the iPad.
nonisolated struct Lenient<Wrapped: Decodable>: Decodable {
    let value: Wrapped?

    init(from decoder: any Decoder) throws {
        value = try? Wrapped(from: decoder)
    }
}

/// The two columns paging depends on, decoded independently of the full
/// row so a row whose body fails to decode can still be counted, deferred
/// and kept from silently moving the watermark past it.
nonisolated struct RowKey: Decodable, Sendable, Equatable {
    let id: UUID
    /// Verbatim server string — full microsecond precision.
    let updatedAtRaw: String

    enum CodingKeys: String, CodingKey {
        case id
        case updatedAtRaw = "updated_at"
    }
}

nonisolated struct PageRow<T: Decodable & Sendable>: Decodable, Sendable {
    let key: RowKey?
    let value: T?

    init(key: RowKey?, value: T?) {
        self.key = key
        self.value = value
    }

    init(from decoder: any Decoder) throws {
        key = try? RowKey(from: decoder)
        value = try? T(from: decoder)
    }
}

// MARK: - Transport

/// The only thing `SupabaseAPI` needs from the network. Injected so the
/// paging/quarantine/auth logic can run against a scripted fake server.
nonisolated protocol SyncTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

nonisolated struct URLSessionTransport: SyncTransport {
    let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        // Never queue a request waiting for the studio Wi-Fi to come back;
        // failing fast keeps state honest and the connectivity monitor
        // triggers a fresh run the moment the network returns.
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}

// MARK: - Client

/// Minimal hand-rolled Supabase client: GoTrue password/refresh grants plus
/// the PostgREST verbs the sync engine needs.
///
/// Declared as an `actor` so JSON encoding/decoding of a full history pull
/// happens off the main thread — the rest of this target is MainActor by
/// default, and a kiosk that stutters mid-punch is worse than a kiosk that
/// syncs a second later.
actor SupabaseAPI {

    /// Total attempts for a request answered with 429 or 5xx.
    static let maxAttempts = 3
    /// Ceiling on a single back-off sleep, whatever `Retry-After` says.
    static let maxRetryDelay: TimeInterval = 20

    private let transport: any SyncTransport
    private let credentials: CredentialStore
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(SupabaseDate.string(from: date))
        }
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = SupabaseDate.parse(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Unrecognized timestamp \"\(raw)\""
                )
            }
            return date
        }
        return decoder
    }()

    private var accessToken: String?
    private var refreshToken: String?
    private var expiresAt: Date?

    /// Server clock from the most recent response's `Date` header. Used to
    /// judge watermark age without trusting the iPad's clock.
    private(set) var lastServerDate: Date?

    /// Requests sent, including retries. Diagnostics only.
    private(set) var requestCount = 0

    init(
        transport: any SyncTransport = URLSessionTransport(),
        credentials: CredentialStore = .live,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.transport = transport
        self.credentials = credentials
        self.sleeper = sleeper
        accessToken = credentials.string(.accessToken)
        refreshToken = credentials.string(.refreshToken)
        expiresAt = credentials.tokenExpiresAt
    }

    // MARK: - Auth

    var hasSession: Bool { !(accessToken ?? "").isEmpty || !(refreshToken ?? "").isEmpty }
    var hasRefreshToken: Bool { !(refreshToken ?? "").isEmpty }

    /// Explicit sign-in used by the admin Cloud Sync screen.
    ///
    /// Verify-then-adopt: the candidate credentials are proven against
    /// GoTrue *before* anything replaces the session already in use, so a
    /// typo on the admin screen can't sign a working kiosk out. On success
    /// the new credentials are persisted here, in the same step.
    func signIn(email: String, password: String) async throws {
        let token = try await fetchToken(
            grant: "password",
            body: ["email": email, "password": password]
        )
        credentials.email = email
        credentials.set(password, for: .password)
        adopt(token)
    }

    /// Cheapest path to a usable bearer token: reuse, refresh, re-login.
    ///
    /// Only a *definitive* rejection from GoTrue invalidates stored tokens.
    /// A transport error, a 429 or a 5xx leaves everything exactly as it
    /// was — the next run simply tries again.
    func ensureSignedIn() async throws {
        if let token = accessToken, !token.isEmpty,
           let expiresAt, expiresAt > Date().addingTimeInterval(60) {
            return
        }

        if let refreshToken, !refreshToken.isEmpty {
            do {
                adopt(try await fetchToken(grant: "refresh_token", body: ["refresh_token": refreshToken]))
                return
            } catch SupabaseError.unauthorized {
                // Revoked / rotated-out refresh token: drop the dead session
                // and fall through to a fresh password grant.
                clearSession()
            }
        }

        let email = credentials.email
        guard !email.isEmpty, let password = credentials.string(.password) else {
            throw SupabaseError.notConfigured
        }
        adopt(try await fetchToken(grant: "password", body: ["email": email, "password": password]))
    }

    func clearSession() {
        accessToken = nil
        refreshToken = nil
        expiresAt = nil
        credentials.remove(.accessToken)
        credentials.remove(.refreshToken)
        credentials.tokenExpiresAt = nil
    }

    /// Forces the next request to refresh. Self-test hook, also used after a 401.
    func expireAccessToken() {
        expiresAt = .distantPast
    }

    private nonisolated struct TokenResponse: Decodable, Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Double?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    /// Runs a GoTrue grant and hands back the token without touching any
    /// stored state, so callers can decide whether the result is worth
    /// adopting.
    private func fetchToken(grant: String, body: [String: String]) async throws -> TokenResponse {
        var components = URLComponents(
            url: SupabaseConfig.projectURL.appending(path: "auth/v1/token"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "grant_type", value: grant)]
        guard let url = components?.url else { throw SupabaseError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(SupabaseConfig.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, http) = try await perform(request)
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 400 || http.statusCode == 401 || http.statusCode == 403 {
                throw SupabaseError.unauthorized
            }
            throw SupabaseError.http(status: http.statusCode, body: snippet(data))
        }

        do {
            return try decoder.decode(TokenResponse.self, from: data)
        } catch {
            throw SupabaseError.decoding(error.localizedDescription)
        }
    }

    /// Installs a freshly granted token as the live session.
    private func adopt(_ token: TokenResponse) {
        accessToken = token.accessToken
        if let refreshed = token.refreshToken, !refreshed.isEmpty {
            refreshToken = refreshed
        }
        expiresAt = Date().addingTimeInterval(token.expiresIn ?? 3600)

        credentials.set(accessToken, for: .accessToken)
        credentials.set(refreshToken, for: .refreshToken)
        credentials.tokenExpiresAt = expiresAt
    }

    // MARK: - PostgREST

    /// One page of a keyset-paged pull. Rows whose body fails to decode
    /// come back with `value == nil` (and, where possible, their `key`) so
    /// the caller can count and defer them instead of losing them.
    func fetchPage<T: Decodable & Sendable>(
        _ type: T.Type,
        table: String,
        query: [URLQueryItem]
    ) async throws -> [PageRow<T>] {
        let data = try await restData(method: "GET", table: table, query: query, body: nil, prefer: nil)
        do {
            return try decoder.decode([PageRow<T>].self, from: data)
        } catch {
            throw SupabaseError.decoding(error.localizedDescription)
        }
    }

    /// `POST` + `resolution=merge-duplicates` is PostgREST's upsert. Rows
    /// carry their primary key, so a re-push after a flaky response is
    /// idempotent rather than duplicating history.
    func upsert<T: Encodable & Sendable>(
        table: String,
        rows: [T],
        onConflict: String? = nil
    ) async throws {
        guard !rows.isEmpty else { return }
        let body = try encode(rows)
        var query: [URLQueryItem] = []
        if let onConflict {
            query.append(URLQueryItem(name: "on_conflict", value: onConflict))
        }
        _ = try await restData(
            method: "POST",
            table: table,
            query: query,
            body: body,
            prefer: "resolution=merge-duplicates,return=minimal"
        )
    }

    func patch<T: Encodable & Sendable>(
        table: String,
        filter: [URLQueryItem],
        payload: T
    ) async throws {
        let body = try encode(payload)
        _ = try await restData(
            method: "PATCH",
            table: table,
            query: filter,
            body: body,
            prefer: "return=minimal"
        )
    }

    /// `POST rest/v1/rpc/<function>`: calls a Postgres function and hands
    /// back its raw JSON answer for the caller to decode as leniently as it
    /// needs. A function that isn't deployed answers 404 (`.http`).
    func rpc<T: Encodable & Sendable>(_ function: String, params: T) async throws -> Data {
        let body = try encode(params)
        return try await restData(method: "POST", table: "rpc/\(function)", query: [], body: body, prefer: nil)
    }

    /// `rpc` with no automatic retry of a 429 or a 5xx, for a write that
    /// must never be sent twice. The one silent re-auth on a 401 stays.
    func rpcWithoutRetry<T: Encodable & Sendable>(_ function: String, params: T) async throws -> Data {
        let body = try encode(params)
        return try await restData(method: "POST", table: "rpc/\(function)", query: [], body: body, prefer: nil, retries: false)
    }

    // MARK: - Plumbing

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try encoder.encode(value)
        } catch {
            throw SupabaseError.decoding(error.localizedDescription)
        }
    }

    private func restData(
        method: String,
        table: String,
        query: [URLQueryItem],
        body: Data?,
        prefer: String?,
        retries: Bool = true
    ) async throws -> Data {
        var attempt = 0
        while true {
            attempt += 1

            var components = URLComponents(
                url: SupabaseConfig.projectURL.appending(path: "rest/v1/\(table)"),
                resolvingAgainstBaseURL: false
            )
            components?.queryItems = query.isEmpty ? nil : query
            // URLComponents leaves `+` alone, and PostgREST decodes a bare
            // `+` as a space — which would corrupt any `+00:00` offset in a
            // pull cursor.
            if let encoded = components?.percentEncodedQuery {
                components?.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
            }
            guard let url = components?.url else { throw SupabaseError.invalidURL }

            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue(SupabaseConfig.publishableKey, forHTTPHeaderField: "apikey")
            if let accessToken, !accessToken.isEmpty {
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let prefer {
                request.setValue(prefer, forHTTPHeaderField: "Prefer")
            }
            request.httpBody = body

            let (data, http) = try await perform(request, retries: retries)

            // One silent re-auth: access tokens expire on their own schedule
            // and a kiosk that has been asleep for a day will always land
            // here on its first request.
            if http.statusCode == 401, attempt == 1 {
                expiresAt = .distantPast
                try await ensureSignedIn()
                continue
            }

            guard (200..<300).contains(http.statusCode) else {
                // 401 means the token is stale or the credentials are wrong;
                // 403 means the token is fine and RLS said no. Conflating
                // them sends the admin off to re-type a working password.
                if http.statusCode == 401 { throw SupabaseError.unauthorized }
                if http.statusCode == 403 { throw SupabaseError.forbidden }
                throw SupabaseError.http(status: http.statusCode, body: snippet(data))
            }
            return data
        }
    }

    /// Sends one request, retrying 429 / 5xx a bounded number of times and
    /// honouring `Retry-After`. Transport failures are not retried here —
    /// they mean "offline", and the connectivity monitor re-triggers.
    private func perform(_ request: URLRequest, retries: Bool = true) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            requestCount += 1
            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await transport.send(request)
            } catch {
                throw SupabaseError.transport(error.localizedDescription)
            }
            if let header = http.value(forHTTPHeaderField: "Date"),
               let serverDate = Self.httpDate(header) {
                lastServerDate = serverDate
            }

            let retryable = http.statusCode == 429 || (500...599).contains(http.statusCode)
            guard retryable, retries, attempt < Self.maxAttempts else { return (data, http) }

            let delay = min(
                Self.maxRetryDelay,
                Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                    ?? (pow(2, Double(attempt - 1)) + Double.random(in: 0...0.5))
            )
            do {
                try await sleeper(delay)
            } catch {
                throw SupabaseError.transport("Cancelled")
            }
        }
    }

    private static func retryAfter(_ header: String?) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let seconds = TimeInterval(header) { return max(0, seconds) }
        if let date = httpDate(header) { return max(0, date.timeIntervalSinceNow) }
        return nil
    }

    private static let httpDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    private static func httpDate(_ raw: String) -> Date? {
        httpDateFormatter.date(from: raw)
    }

    /// Error bodies from PostgREST can be long; the toast/admin screen only
    /// needs enough to identify the constraint that blew up.
    private nonisolated func snippet(_ data: Data) -> String {
        String(decoding: data.prefix(400), as: UTF8.self)
    }
}
