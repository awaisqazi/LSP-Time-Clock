import Foundation

// MARK: - Shift Tasks editor: the server
//
// The editor talks to the server through this protocol only, so the
// self-test and the DEBUG demo can put the in-memory stand-in
// (`ShiftTaskAdminStandIn`) in its place. Every call throws
// `ShiftAdminError` and nothing else.
//
// Reads take no badge. The four writes take the scanned badge's tag
// (`RFIDTag.normalize` of the scan, the string the clock-in uses) and refuse
// locally to go out with an empty one. The tag is never logged or stored.

protocol ShiftTaskAdminBackend: AnyObject {
    /// The slug being edited: "studio", or "studio-dev" for the test list.
    var slug: String { get }
    /// `studio_ops_assign_list` for the dates `from` to `to`.
    func list(from: String, to: String) async throws -> ShiftAssignList
    /// `studio_ops_assign_library`.
    func library() async throws -> [ShiftLibraryGroup]
    /// `studio_ops_assign_history`, newest first; `before` pages back.
    func history(limit: Int, before: Int64?) async throws -> [ShiftHistoryEntry]
    /// `studio_ops_editor_check`. Writes nothing.
    func checkEditor(badge: String) async throws -> ShiftEditorIdentity
    /// `studio_ops_assign_save`; answers the row as stored (nil when the
    /// answer's row cannot be read).
    @discardableResult
    func save(_ assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment?
    /// `studio_ops_assign_delete`. Fine when the row is already gone.
    func delete(id: String, badge: String) async throws
    /// `studio_ops_assign_skip`.
    @discardableResult
    func skip(id: String, date: String, skip: Bool, badge: String) async throws -> ShiftAssignment?
    /// `studio_ops_assign_override`; answers the new one-day row.
    @discardableResult
    func override(id: String, date: String, assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment?
}

extension ShiftTaskAdminBackend {
    /// Runs one planned call.
    func perform(_ call: ShiftBackendCall, badge: String) async throws {
        switch call {
        case .save(let payload): try await save(payload, badge: badge)
        case .delete(let id): try await delete(id: id, badge: badge)
        case .skip(let id, let date, let skip): try await self.skip(id: id, date: date, skip: skip, badge: badge)
        case .override(let id, let date, let payload): try await override(id: id, date: date, assignment: payload, badge: badge)
        }
    }
}

/// The RPC function names. They live here, not in `SyncWireTypes.swift`.
nonisolated enum ShiftAdminRPC {
    static let list = "studio_ops_assign_list"
    static let library = "studio_ops_assign_library"
    static let history = "studio_ops_assign_history"
    static let editorCheck = "studio_ops_editor_check"
    static let save = "studio_ops_assign_save"
    static let delete = "studio_ops_assign_delete"
    static let skip = "studio_ops_assign_skip"
    static let override = "studio_ops_assign_override"
}

/// The live backend, on `SupabaseAPI.rpc`.
final class ShiftTaskAdminLiveBackend: ShiftTaskAdminBackend {
    let slug: String
    /// Longest wait for one call, in seconds.
    let timeout: TimeInterval
    private let api: SupabaseAPI
    private let isConfigured: () -> Bool
    private let isOnline: () -> Bool
    private let now: () -> Date

    init(api: SupabaseAPI,
         slug: String = SupabaseConfig.studioOpsSlug,
         timeout: TimeInterval = 12,
         isConfigured: @escaping () -> Bool,
         isOnline: @escaping () -> Bool = { true },
         now: @escaping () -> Date = Date.init) {
        self.api = api
        self.slug = slug
        self.timeout = timeout
        self.isConfigured = isConfigured
        self.isOnline = isOnline
        self.now = now
    }

    // MARK: Reads

    func list(from: String, to: String) async throws -> ShiftAssignList {
        let data = try await call(ShiftAdminRPC.list, ["p_slug": .string(slug), "p_from": .string(from), "p_to": .string(to)], write: false)
        return try Self.unwrap(ShiftAdminDecode.list(data, fallbackToday: ShiftAdmin.today(now: now())))
    }

    func library() async throws -> [ShiftLibraryGroup] {
        let data = try await call(ShiftAdminRPC.library, ["p_slug": .string(slug)], write: false)
        return try Self.unwrap(ShiftAdminDecode.library(data))
    }

    func history(limit: Int, before: Int64?) async throws -> [ShiftHistoryEntry] {
        var params: [String: ShiftJSON] = ["p_slug": .string(slug), "p_limit": .int(limit)]
        if let before { params["p_before"] = .int(Int(before)) }
        let data = try await call(ShiftAdminRPC.history, params, write: false)
        return try Self.unwrap(ShiftAdminDecode.history(data))
    }

    func checkEditor(badge: String) async throws -> ShiftEditorIdentity {
        let tag = try Self.tag(badge)
        let data = try await call(ShiftAdminRPC.editorCheck, ["p_slug": .string(slug), "p_badge": .string(tag)], write: false)
        return try Self.unwrap(ShiftAdminDecode.editor(data))
    }

    // MARK: Writes

    @discardableResult
    func save(_ assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? {
        let tag = try Self.tag(badge)
        let data = try await call(ShiftAdminRPC.save, [
            "p_slug": .string(slug), "p_assignment": .object(assignment), "p_badge": .string(tag),
        ], write: true)
        return try Self.unwrap(ShiftAdminDecode.written(data), write: true)
    }

    func delete(id: String, badge: String) async throws {
        let tag = try Self.tag(badge)
        let data = try await call(ShiftAdminRPC.delete, [
            "p_slug": .string(slug), "p_id": .string(id), "p_badge": .string(tag),
        ], write: true)
        _ = try Self.unwrap(ShiftAdminDecode.deleted(data), write: true)
    }

    @discardableResult
    func skip(id: String, date: String, skip: Bool, badge: String) async throws -> ShiftAssignment? {
        let tag = try Self.tag(badge)
        let data = try await call(ShiftAdminRPC.skip, [
            "p_slug": .string(slug), "p_id": .string(id), "p_date": .string(date), "p_skip": .bool(skip),
            "p_badge": .string(tag),
        ], write: true)
        return try Self.unwrap(ShiftAdminDecode.written(data), write: true)
    }

    @discardableResult
    func override(id: String, date: String, assignment: [String: ShiftJSON], badge: String) async throws -> ShiftAssignment? {
        let tag = try Self.tag(badge)
        let data = try await call(ShiftAdminRPC.override, [
            "p_slug": .string(slug), "p_id": .string(id), "p_date": .string(date),
            "p_assignment": .object(assignment), "p_badge": .string(tag),
        ], write: true)
        return try Self.unwrap(ShiftAdminDecode.written(data), write: true)
    }

    // MARK: Plumbing

    /// The tag to send: the scan as the clock-in reads it. An empty one
    /// never goes out.
    static func tag(_ badge: String) throws -> String {
        let tag = RFIDTag.normalize(badge)
        guard !tag.isEmpty else { throw ShiftAdminError.missingBadge }
        return tag
    }

    /// The answer's value, or the error it stands for. A write whose 2xx
    /// answer cannot be read may still have been saved, so it is
    /// `cannotTellIfSaved`, never "nothing was saved".
    static func unwrap<Value>(_ answer: ShiftAdminDecode.Answer<Value>, write: Bool = false) throws -> Value {
        switch answer {
        case .ok(let value): return value
        case .refused(let reason, let latest): throw ShiftAdminError.refused(reason, latest: latest)
        case .unreadable: throw write ? ShiftAdminError.cannotTellIfSaved : ShiftAdminError.unexpected(status: 200)
        }
    }

    /// One RPC with the time limit, its failure mapped to `ShiftAdminError`.
    /// A write goes out once: no automatic retry of a 429 or a 5xx, since a
    /// 5xx can come after the database saved it and a second send would
    /// add a duplicate row or answer `changed` or `bad-assignment`.
    private func call(_ function: String, _ params: [String: ShiftJSON], write: Bool) async throws -> Data {
        guard isConfigured() else { throw ShiftAdminError.notConfigured }
        guard isOnline() else { throw ShiftAdminError.noConnection }
        let api = self.api
        let request = Task {
            write ? try await api.rpcWithoutRetry(function, params: params) : try await api.rpc(function, params: params)
        }
        let limit = timeout
        let timer = Task {
            try? await Task.sleep(for: .seconds(limit))
            request.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await request.value
            } onCancel: {
                request.cancel()
            }
        } catch {
            throw Self.map(error, write: write)
        }
    }

    /// The error the editor can act on. "Not switched on yet" is only HTTP
    /// 404 with PostgREST code `PGRST202` (function not found); any other
    /// 404 is not. A write that got no answer, or a 5xx that may have come
    /// after the database did its part, cannot tell whether it saved. A 429
    /// was not processed, so it stays `unexpected(status: 429)`: nothing
    /// was saved.
    static func map(_ error: any Error, write: Bool) -> ShiftAdminError {
        if let mapped = error as? ShiftAdminError { return mapped }
        guard let error = error as? SupabaseError else {
            return write ? .cannotTellIfSaved : .noConnection
        }
        switch error {
        case .notConfigured:
            return .notConfigured
        case .transport:
            return write ? .cannotTellIfSaved : .noConnection
        case .forbidden:
            return .refused(.forbidden, latest: nil)
        case .unauthorized:
            return .unexpected(status: 401)
        case .http(let status, let body):
            if status == 404 && body.contains("PGRST202") { return .notSwitchedOn }
            if write && (500...599).contains(status) { return .cannotTellIfSaved }
            return .unexpected(status: status)
        case .invalidURL, .decoding:
            return .unexpected(status: 0)
        }
    }
}
