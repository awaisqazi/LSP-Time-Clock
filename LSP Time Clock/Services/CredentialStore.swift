import Foundation
import Security

// MARK: - Keychain

/// Thin, synchronous wrapper over the generic-password Keychain class.
///
/// Every item is written `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`:
/// readable by the unattended kiosk after the first unlock following a
/// reboot, never synced to iCloud, and never restored onto a different iPad
/// from a backup.
nonisolated struct KeychainStore: Sendable {
    let service: String

    struct Failure: Error, Sendable, Equatable {
        let status: OSStatus
        var message: String {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        }
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// `.success(nil)` means "definitely not there"; any other Keychain
    /// error is reported as a failure so callers can fall back instead of
    /// concluding the credential is gone.
    func read(_ account: String) -> Result<String?, Failure> {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .failure(Failure(status: errSecDecode)) }
            return .success(String(decoding: data, as: UTF8.self))
        case errSecItemNotFound:
            return .success(nil)
        default:
            return .failure(Failure(status: status))
        }
    }

    func write(_ value: String, account: String) -> Result<Void, Failure> {
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery(account) as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return .success(()) }
        guard updateStatus == errSecItemNotFound else { return .failure(Failure(status: updateStatus)) }

        var add = baseQuery(account)
        add.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        return addStatus == errSecSuccess ? .success(()) : .failure(Failure(status: addStatus))
    }

    func delete(_ account: String) -> Result<Void, Failure> {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        return (status == errSecSuccess || status == errSecItemNotFound)
            ? .success(())
            : .failure(Failure(status: status))
    }
}

// MARK: - Credential store

/// Secrets the sync layer keeps. Raw values double as the legacy
/// `UserDefaults` keys and as the Keychain account names, so migration is a
/// straight copy.
nonisolated enum CredentialKey: String, CaseIterable, Sendable {
    case password = "supabase.devicePassword"
    case accessToken = "supabase.accessToken"
    case refreshToken = "supabase.refreshToken"
}

/// Where a credential currently lives — surfaced on the admin screen so a
/// Keychain that refuses writes is visible rather than silent.
nonisolated enum CredentialLocation: String, Sendable {
    case keychain
    case userDefaults
    case none
}

/// Device credential + session storage with a fail-safe Keychain migration.
///
/// Invariant that makes the fallback safe: **a `UserDefaults` copy, when
/// present, is never older than the Keychain copy.** Every write either
/// lands in the Keychain, is read back and verified, and *then* deletes the
/// `UserDefaults` copy — or, if any Keychain step fails, it lands in
/// `UserDefaults` instead. Reads therefore prefer `UserDefaults` and fall
/// back to the Keychain, and a Keychain that is temporarily unreadable
/// (locked device, missing entitlement) can never sign a working kiosk out.
nonisolated struct CredentialStore: Sendable {
    /// nil disables the Keychain entirely (self-test sandboxes).
    let keychain: KeychainStore?
    /// nil = `UserDefaults.standard`.
    let defaultsSuite: String?

    static let live = CredentialStore(
        keychain: KeychainStore(service: "com.fez.LSP-Time-Clock.supabase"),
        defaultsSuite: nil
    )

    var defaults: UserDefaults {
        if let defaultsSuite, let suite = UserDefaults(suiteName: defaultsSuite) { return suite }
        return .standard
    }

    // MARK: Non-secret settings (UserDefaults only)

    private static let emailKey = "supabase.deviceEmail"
    private static let expiresAtKey = "supabase.tokenExpiresAt"

    var email: String {
        get { defaults.string(forKey: Self.emailKey) ?? SupabaseConfig.defaultDeviceEmail }
        nonmutating set { defaults.set(newValue, forKey: Self.emailKey) }
    }

    var hasStoredEmail: Bool { defaults.object(forKey: Self.emailKey) != nil }

    var tokenExpiresAt: Date? {
        get {
            let raw = defaults.double(forKey: Self.expiresAtKey)
            return raw > 0 ? Date(timeIntervalSince1970: raw) : nil
        }
        nonmutating set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Self.expiresAtKey)
            } else {
                defaults.removeObject(forKey: Self.expiresAtKey)
            }
        }
    }

    // MARK: Secrets

    func string(_ key: CredentialKey) -> String? {
        if let fallback = defaults.string(forKey: key.rawValue), !fallback.isEmpty { return fallback }
        guard let keychain, case .success(let value?) = keychain.read(key.rawValue), !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Writes (or, for nil/empty, removes) a secret. Returns where it ended up.
    @discardableResult
    func set(_ value: String?, for key: CredentialKey) -> CredentialLocation {
        guard let value, !value.isEmpty else {
            remove(key)
            return .none
        }
        if writeVerified(value, key: key) {
            defaults.removeObject(forKey: key.rawValue)
            return .keychain
        }
        defaults.set(value, forKey: key.rawValue)
        return .userDefaults
    }

    func remove(_ key: CredentialKey) {
        defaults.removeObject(forKey: key.rawValue)
        _ = keychain?.delete(key.rawValue)
    }

    func location(of key: CredentialKey) -> CredentialLocation {
        if let fallback = defaults.string(forKey: key.rawValue), !fallback.isEmpty { return .userDefaults }
        if let keychain, case .success(let value?) = keychain.read(key.rawValue), !value.isEmpty {
            return .keychain
        }
        return .none
    }

    var hasAnyStoredSecret: Bool {
        CredentialKey.allCases.contains { string($0) != nil }
    }

    var isConfigured: Bool {
        !email.trimmingCharacters(in: .whitespaces).isEmpty && string(.password) != nil
    }

    // MARK: Migration

    nonisolated enum MigrationOutcome: Equatable, Sendable {
        case nothingToMigrate
        case migrated
        /// Keychain write or read-back failed; the secret stays (and keeps
        /// working) in UserDefaults and migration is retried next launch.
        case keptInUserDefaults(String)
    }

    /// Copy → read back → verify → only then delete the UserDefaults copy.
    /// Idempotent and safe to run on every launch.
    @discardableResult
    func migrateFromUserDefaults() -> [CredentialKey: MigrationOutcome] {
        var outcomes: [CredentialKey: MigrationOutcome] = [:]
        for key in CredentialKey.allCases {
            guard let legacy = defaults.string(forKey: key.rawValue), !legacy.isEmpty else {
                outcomes[key] = .nothingToMigrate
                continue
            }
            guard let keychain else {
                outcomes[key] = .keptInUserDefaults("Keychain disabled")
                continue
            }
            switch keychain.write(legacy, account: key.rawValue) {
            case .failure(let failure):
                outcomes[key] = .keptInUserDefaults(failure.message)
                continue
            case .success:
                break
            }
            switch keychain.read(key.rawValue) {
            case .success(let readBack?) where readBack == legacy:
                defaults.removeObject(forKey: key.rawValue)
                outcomes[key] = .migrated
            case .success:
                outcomes[key] = .keptInUserDefaults("Keychain read-back did not match")
            case .failure(let failure):
                outcomes[key] = .keptInUserDefaults(failure.message)
            }
        }
        return outcomes
    }

    private func writeVerified(_ value: String, key: CredentialKey) -> Bool {
        guard let keychain else { return false }
        guard case .success = keychain.write(value, account: key.rawValue) else { return false }
        guard case .success(let readBack?) = keychain.read(key.rawValue) else { return false }
        return readBack == value
    }
}
