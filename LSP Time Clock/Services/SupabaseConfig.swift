import Foundation

/// Static endpoint configuration plus the device identity the kiosk syncs
/// under. Secrets (password, access/refresh tokens) live in
/// `CredentialStore` — the Keychain, with a verified fallback to
/// `UserDefaults` if the Keychain ever refuses a write. Non-secret sync
/// bookkeeping lives in `SyncStateStore`.
nonisolated enum SupabaseConfig {

    // MARK: - Fixed project settings

    static let projectURL = URL(string: "https://jcseaxtvsozylsbmykka.supabase.co")!

    /// Publishable (anon-role) key. Safe to embed: it grants nothing on its
    /// own — every table is RLS-gated behind the signed-in machine account.
    static let publishableKey = "sb_publishable_ByKQH4QqhYhrT7K-gqEhsw_zqdEvkB_"

    static let defaultDeviceEmail = "timeclock-kiosk@latinasweatproject.com"

    /// Studio operations manual the coordinators' assigned tasks come from
    /// (`studio-dev` is the website's throwaway test copy).
    static let studioOpsSlug = "studio"

    /// The coordinators' phone checklist. Takes `?punch=<punch uuid>` to
    /// open one coordinator's own checklist (see `ShiftTasks.checklistURL`).
    static let checklistURL = URL(string: "https://latinasweatproject.com/checklist/")!

    /// Whether a coordinator's mid-shift save ("Save and keep working") is
    /// sent on its own, as `studio_ops_kiosk_signoff` with `p_submit: false`.
    /// MUST stay false until the website side confirms that argument is
    /// live: until then drafts stay on the iPad and reach the server folded
    /// into the final sign-off at clock-out, and every request is exactly
    /// what it was before mid-shift saves existed.
    static let midShiftSaveIsLive = false

    /// How far back an incremental pull reaches behind the stored watermark
    /// until that watermark has settled. Covers a row stamped by a BEFORE
    /// trigger at time T but committed a little later, after we had already
    /// read past T (assumes no write transaction stays open longer than
    /// this). See `PullWatermark.settled`.
    static let pullOverlap: TimeInterval = 60

    // MARK: - Credentials (thin facade over the live store)

    static var deviceEmail: String {
        get { CredentialStore.live.email }
        set { CredentialStore.live.email = newValue }
    }

    /// Sync is opt-in: with no password stored the engine bails out
    /// silently on every trigger so a studio that hasn't been set up yet
    /// behaves exactly like the old offline-only build.
    static var isConfigured: Bool { CredentialStore.live.isConfigured }

    // MARK: - Legacy keys (read once for migration)

    /// The single pull watermark shared by employees and punches in builds
    /// before per-table paging. Only read by `SyncStateStore`'s migration.
    static let legacyPullWatermarkKey = "supabase.pullWatermark"

    // MARK: - Device identity

    /// Primary key of this kiosk's row in `timeclock_kiosk_status`, resolved
    /// once per process. See `KioskIdentity`.
    static let kioskID: String = KioskIdentity.resolve()

    /// Human-friendly name for this iPad ("Mural Park front desk"), sent in
    /// the heartbeat so the portal can tell kiosks apart.
    static var deviceLabel: String {
        get { UserDefaults.standard.string(forKey: KioskIdentity.labelKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(String(trimmed.prefix(80)), forKey: KioskIdentity.labelKey)
        }
    }

    // MARK: - Build identity

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// Hardware identifier ("iPad15,7"), or the simulated model when running
    /// in the simulator.
    static var deviceModel: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return "\(simulated) (Simulator)"
        }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "iPadOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

/// Per-device kiosk id.
///
/// Builds before this one hard-coded `studio-ipad`, and the portal already
/// has a status row under that key. An install that was already set up by
/// an older build is that iPad, so it keeps the legacy id and its row
/// continues; a brand-new install generates its own id so a second iPad —
/// e.g. the one being set up at the new space — never overwrites the first
/// one's status row.
///
/// "Already set up" is judged from the legacy *UserDefaults* keys only
/// (old builds kept the password, tokens and watermark there). Keychain
/// items are deliberately ignored: they survive deleting the app, so a test
/// iPad that was wiped and reinstalled would otherwise claim `studio-ipad`.
/// Must run before the Keychain migration removes the UserDefaults copies;
/// the decision is persisted the first time and never revisited.
nonisolated enum KioskIdentity {
    static let legacyID = "studio-ipad"
    static let idKey = "sync.kioskID"
    static let labelKey = "sync.deviceLabel"

    static let legacyInstallKeys = [
        "supabase.devicePassword",
        "supabase.accessToken",
        "supabase.refreshToken",
        "supabase.deviceEmail",
    ]

    static func resolve(defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: idKey), !existing.isEmpty { return existing }
        let hasLegacyKey = legacyInstallKeys.contains { key in
            guard let value = defaults.string(forKey: key) else { return false }
            return !value.isEmpty
        }
        let isExistingInstall = hasLegacyKey
            || defaults.double(forKey: SupabaseConfig.legacyPullWatermarkKey) > 0
        let id = isExistingInstall
            ? legacyID
            : "ipad-\(UUID().uuidString.prefix(8).lowercased())"
        defaults.set(id, forKey: idKey)
        return id
    }
}
