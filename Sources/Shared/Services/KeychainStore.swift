import Foundation
import Security

/// Sichere Ablage für Zugangsdaten.
///
/// - Auf iOS (und signierten macOS-Builds mit Data-Protection-Keychain) werden
///   Einträge direkt im System-Schlüsselbund (`kSecClassGenericPassword`,
///   `kSecAttrAccessibleAfterFirstUnlock`, optional `KeychainAccessGroup`) abgelegt.
/// - Auf unsignierten/ad-hoc-macOS-Builds sowie unter `XCTest` greift der atomar
///   per `ProtectedFileWriter` (`0o600`, ohne TOCTOU-Fenster) geschützte JSON-Store.
/// - Klartext-Nutzerpasswörter (`"password"`) werden niemals persistent abgelegt;
///   Altbestände aus `credentials.json` werden beim Laden bereinigt.
enum KeychainStore {
    enum KeychainStoreError: LocalizedError {
        case osStatus(OSStatus)
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .osStatus(let status):
                return "Keychain operation failed with OSStatus \(status)"
            case .encodingFailed:
                return "Failed to encode credential value as UTF-8"
            }
        }
    }

    private static let service = "com.ralksta.immichmac"
    /// Veralteter Schlüssel für Klartext-Passwörter — wird beim Laden entfernt und nie gespeichert.
    static let deprecatedPasswordKey = "password"
    /// Schlüssel der Immich-Verbindung — werden beim Abmelden gelöscht.
    static let connectionKeys = ["serverURL", "externalServerURL", "apiKey", "sessionToken", "email", "trustedCertificates"]
    /// App-eigene Geheimnisse, die eine Ab-/Neuanmeldung überleben sollen.
    static let appKeys = ["geminiApiKey"]
    static let allKeys = connectionKeys + appKeys

    /// Schlüssel des Gemini-API-Keys für den KI-Zuschnitt.
    static let geminiApiKeyKey = "geminiApiKey"

    // One-time migration flags
    private static let userDefaultsMigrationKey = "com.immichmac.keychain_migrated"
    private static let fileMigrationKey = "com.immichmac.file_credentials_migrated"

    /// Optionale Keychain Access Group aus der `Info.plist` (`KeychainAccessGroup`),
    /// sofern ohne unaufgelösten `$(...)`-Platzhalter konfiguriert.
    private static var configuredAccessGroup: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "KeychainAccessGroup") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    /// Prüft, ob die Code-Signing-Entitlements unter macOS den Zugriff auf die
    /// Data-Protection-Keychain (`kSecUseDataProtectionKeychain`) erlauben.
    /// Ohne App-Sandbox, `com.apple.application-identifier` (Provisioning Profile)
    /// oder `keychain-access-groups` schlägt `SecItemAdd` mit `errSecMissingEntitlement` (-34018) fehl.
    static func hasMacDataProtectionEntitlements(_ entitlements: [String: Any]?) -> Bool {
        guard let entitlements else { return false }
        if (entitlements["com.apple.security.app-sandbox"] as? Bool) == true {
            return true
        }
        if let appId = entitlements["com.apple.application-identifier"] as? String,
           !appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let groups = entitlements["keychain-access-groups"] as? [String],
           groups.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        return false
    }

    /// Entscheidet einmalig pro Prozess, ob die echte System-Keychain verwendet wird.
    /// Unter `XCTest` immer `false` (isoliertes Prozess-Tempverzeichnis statt echtem Schlüsselbund).
    static let useSystemKeychain: Bool = {
        guard !AppEnvironment.isRunningTests else { return false }
        #if !os(macOS)
        return true
        #else
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return false
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamId = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamId.isEmpty else {
            return false
        }
        let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let adHocFlag: UInt32 = 0x0002
        guard (flags & adHocFlag) == 0 else {
            return false
        }
        guard hasMacDataProtectionEntitlements(info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]) else {
            return false
        }
        // Echten Schreib-/Lösch-Check fahren: SecItemCopyMatching liefert auch ohne Entitlements
        // teils nur errSecItemNotFound (-25300), während SecItemAdd mit -34018 scheitert.
        var probeQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "__keychain_probe__",
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup = configuredAccessGroup {
            probeQuery[kSecAttrAccessGroup as String] = accessGroup
        }
        SecItemDelete(probeQuery as CFDictionary)
        var addProbe = probeQuery
        addProbe[kSecValueData as String] = Data([0x01])
        addProbe[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addProbe as CFDictionary, nil)
        SecItemDelete(probeQuery as CFDictionary)
        return addStatus == errSecSuccess
        #endif
    }()

    /// In-memory credential store.
    ///
    /// Zugriff ausschließlich unter ``lock`` — die statischen Methoden sind
    /// synchron und werden aus beliebigen Threads aufgerufen (Verbindungsaufbau,
    /// Sync-Tasks, UI). Ohne Absicherung verliert das Dictionary bei parallelen
    /// Schreibvorgängen Einträge oder korrumpiert seinen Speicher.
    nonisolated(unsafe) private static var credentials = [String: String]()

    private static let lock = NSLock()

    /// Führt `body` unter dem Lock aus.
    private static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Path to the credentials file.
    private static var credentialsFileURL: URL {
        AppEnvironment.supportDirectory.appending(path: "credentials.json")
    }

    // MARK: - Bulk Load

    /// Reads all credentials from Keychain / disk into memory.
    /// Migrates legacy file/Keychain/UserDefaults entries and strips any legacy plaintext password.
    static func loadAll() {
        var fileDict: [String: String] = [:]
        var fileExisted = false
        var hadLegacyPassword = false

        if let data = try? Data(contentsOf: credentialsFileURL),
           var decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            fileExisted = true
            if decoded.removeValue(forKey: deprecatedPasswordKey) != nil {
                hadLegacyPassword = true
            }
            fileDict = decoded
        }

        if useSystemKeychain {
            var loaded: [String: String] = [:]
            for key in allKeys {
                if let value = readFromKeychain(key: key) {
                    loaded[key] = value
                }
            }

            // Rückwärtskompatible Migration aus bestehender credentials.json in die System-Keychain.
            if fileExisted {
                var migrationFailed = false
                for (key, value) in fileDict where key != deprecatedPasswordKey && loaded[key] == nil {
                    loaded[key] = value
                    do {
                        try writeToKeychain(key: key, value: value)
                    } catch {
                        migrationFailed = true
                        AppLogger.app.error("KeychainStore: Migration für '\(key, privacy: .public)' fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                    }
                }
                try? deleteFromKeychain(key: deprecatedPasswordKey)
                if !migrationFailed {
                    try? FileManager.default.removeItem(at: credentialsFileURL)
                } else if hadLegacyPassword {
                    if fileDict.isEmpty {
                        try? FileManager.default.removeItem(at: credentialsFileURL)
                    } else if let sanitizedData = try? JSONEncoder().encode(fileDict) {
                        try? Self.writeProtected(sanitizedData, to: credentialsFileURL)
                    }
                }
            }

            withLock { credentials = loaded }
        } else {
            withLock {
                credentials = fileDict
                if hadLegacyPassword {
                    if credentials.isEmpty {
                        try? FileManager.default.removeItem(at: credentialsFileURL)
                    } else {
                        do {
                            try writeToDiskLockedOrThrow()
                        } catch {
                            AppLogger.app.error("KeychainStore: Bereinigung des Legacy-Passworts fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
            }
        }

        // Skipped under XCTest: migrations delete legacy Keychain entries and write
        // flags to the real UserDefaults — test runs must not touch either.
        guard !AppEnvironment.isRunningTests else { return }
        if !useSystemKeychain {
            migrateFromKeychainIfNeeded()
        }
        migrateFromUserDefaultsIfNeeded()
    }

    // MARK: - Public API

    static func save(key: String, value: String) {
        do {
            try saveOrThrow(key: key, value: value)
        } catch {
            AppLogger.app.error("KeychainStore.save('\(key, privacy: .public)') fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func saveOrThrow(key: String, value: String) throws {
        if key == deprecatedPasswordKey {
            try withLock {
                let hadValue = credentials.removeValue(forKey: deprecatedPasswordKey) != nil
                if useSystemKeychain {
                    try deleteFromKeychain(key: deprecatedPasswordKey)
                } else if hadValue {
                    try persistFileStateLockedOrThrow()
                }
            }
            return
        }

        try withLock {
            credentials[key] = value
            if useSystemKeychain {
                try writeToKeychain(key: key, value: value)
            } else {
                try writeToDiskLockedOrThrow()
            }
        }
    }

    static func read(key: String) -> String? {
        guard key != deprecatedPasswordKey else { return nil }
        return withLock { credentials[key] }
    }

    static func delete(key: String) {
        withLock {
            credentials[key] = nil
            if useSystemKeychain {
                do {
                    try deleteFromKeychain(key: key)
                } catch {
                    AppLogger.app.error("KeychainStore.delete('\(key, privacy: .public)') fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                }
            } else {
                do {
                    try persistFileStateLockedOrThrow()
                } catch {
                    AppLogger.app.error("KeychainStore.delete('\(key, privacy: .public)') Disk-Fehler: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// Löscht die Verbindungsdaten (Abmelden). App-eigene Schlüssel wie der
    /// Gemini-API-Key bleiben erhalten — ein Serverwechsel ist kein Grund, sie zu
    /// verlieren.
    static func deleteAll() {
        withLock {
            for key in connectionKeys { credentials[key] = nil }
            credentials[deprecatedPasswordKey] = nil
            if useSystemKeychain {
                for key in connectionKeys + [deprecatedPasswordKey] {
                    do {
                        try deleteFromKeychain(key: key)
                    } catch {
                        AppLogger.app.error("KeychainStore.deleteAll('\(key, privacy: .public)') fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                    }
                }
            } else {
                do {
                    try persistFileStateLockedOrThrow()
                } catch {
                    AppLogger.app.error("KeychainStore.deleteAll Disk-Fehler: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    // MARK: - Private System Keychain I/O

    private static func keychainQuery(for key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        if let accessGroup = configuredAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func readFromKeychain(key: String) -> String? {
        var query = keychainQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    private static func writeToKeychain(key: String, value: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainStoreError.encodingFailed
        }

        let matchQuery = keychainQuery(for: key)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(updateStatus)
        }

        var addQuery = matchQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.osStatus(addStatus)
        }
    }

    private static func deleteFromKeychain(key: String) throws {
        let query = keychainQuery(for: key)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(status)
        }
    }

    // MARK: - Private File I/O

    /// Writes the current credentials dictionary to disk with owner-only permissions.
    ///
    /// Nur mit gehaltenem ``lock`` aufrufen: die Methode liest ``credentials``,
    /// und das Schreiben gehört in dieselbe kritische Sektion wie die Änderung —
    /// sonst kann ein älterer Stand einen neueren auf der Platte überholen.
    private static func writeToDiskLockedOrThrow() throws {
        let data = try JSONEncoder().encode(credentials)
        try Self.writeProtected(data, to: credentialsFileURL)
    }

    private static func persistFileStateLockedOrThrow() throws {
        if credentials.isEmpty {
            if FileManager.default.fileExists(atPath: credentialsFileURL.path) {
                try FileManager.default.removeItem(at: credentialsFileURL)
            }
        } else {
            try writeToDiskLockedOrThrow()
        }
    }

    /// Schreibt atomar ohne TOCTOU-Fenster mit Modus `0o600`, vom Backup ausgeschlossen
    /// und auf iOS mit `completeUntilFirstUserAuthentication` vor dem ersten Byte.
    static func writeProtected(_ data: Data, to url: URL) throws {
        try ProtectedFileWriter.writeProtected(data, to: url)
    }

    // MARK: - Migration: Legacy Keychain → File

    /// One-time migration from the legacy Keychain to file-based storage.
    /// Merges migrated keys into the existing credentials dict so no data is lost.
    private static func migrateFromKeychainIfNeeded() {
        let defaults = AppEnvironment.defaults
        guard !defaults.bool(forKey: fileMigrationKey) else { return }

        // Legacy-Werte außerhalb des Locks einsammeln — der Keychain-Zugriff
        // gehört nicht in die kritische Sektion.
        var legacyValues: [String: String] = [:]
        for key in allKeys {
            if let value = readFromLegacyKeychain(key: key) {
                legacyValues[key] = value
                deleteFromLegacyKeychain(key: key)
            }
        }

        let migrated = withLock { () -> Int in
            var count = 0
            for (key, value) in legacyValues where key != deprecatedPasswordKey && credentials[key] == nil {
                // Only overwrite if we don't already have a value from the file
                credentials[key] = value
                count += 1
            }
            if count > 0 { try? writeToDiskLockedOrThrow() }
            return count
        }

        if migrated > 0 {
            AppLogger.app.info("Migrated \(migrated) credential(s) from Keychain to file storage")
        }

        defaults.set(true, forKey: fileMigrationKey)
    }

    /// Read from the legacy Keychain (for migration only).
    private static func readFromLegacyKeychain(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    /// Delete from the legacy Keychain (for migration only).
    private static func deleteFromLegacyKeychain(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Migration: UserDefaults → File

    /// One-time migration from UserDefaults → file storage.
    /// Merges migrated keys; does not overwrite values already present in the file.
    static func migrateFromUserDefaultsIfNeeded() {
        let defaults = AppEnvironment.defaults
        guard !defaults.bool(forKey: userDefaultsMigrationKey) else { return }

        let oldPrefix = "com.immichmac."

        var legacyValues: [String: String] = [:]
        for key in allKeys {
            if let value = defaults.string(forKey: oldPrefix + key) {
                legacyValues[key] = value
                defaults.removeObject(forKey: oldPrefix + key)
            }
        }

        let migrated = withLock { () -> Int in
            var count = 0
            for (key, value) in legacyValues where key != deprecatedPasswordKey && credentials[key] == nil {
                // Only overwrite if we don't already have a value from the file
                credentials[key] = value
                if useSystemKeychain {
                    try? writeToKeychain(key: key, value: value)
                }
                count += 1
            }
            if count > 0 && !useSystemKeychain { try? writeToDiskLockedOrThrow() }
            return count
        }

        if migrated > 0 {
            AppLogger.app.info("Migrated \(migrated) credential(s) from UserDefaults to file storage")
        }

        defaults.set(true, forKey: userDefaultsMigrationKey)
    }
}
