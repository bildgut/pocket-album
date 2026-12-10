import CryptoKit
import FileProvider
import Foundation
import Observation
import OSLog
import UIKit
import UniformTypeIdentifiers

/// Verwaltet die iOS-File-Provider-Domain („Immich“ in der Dateien-App) und
/// synchronisiert die Server-Konfiguration samt Zertifikat-Pin und Session-Token
/// atomar für `PocketAlbumFileProvider` und `PocketAlbumMessages` in die App Group
/// `group.com.ralksta.pocketalbum`.
@MainActor
@Observable
final class PhoneDriveService {
    static let shared = PhoneDriveService()

    static let appGroupIdentifier = "group.com.ralksta.pocketalbum"
    static let domainIdentifier = NSFileProviderDomainIdentifier("com.ralksta.pocketalbum.immich")
    static let domainDisplayName = "Immich"

    static let enabledDefaultsKey = "phone.fp.enabled"
    static let uploadEnabledDefaultsKey = "phone.fp.uploadEnabled"
    static let uploadFoldersAsAlbumsDefaultsKey = "phone.fp.uploadFoldersAsAlbums"
    static let maxPeopleDefaultsKey = "phone.fp.maxPeopleCount"
    private static let schemaVersionDefaultsKey = "phone.fp.schemaVersion"
    private static let accountKeyDefaultsKey = "phone.fp.accountKey"
    private static let itemFormatDefaultsKey = "phone.fp.itemFormat"

    private static let currentSchemaVersion = 4
    private static let currentItemFormatTag = "v4"
    private static let wakeInterval: Duration = .seconds(10)

    private static let recentContainerRaw = "folder:recent:v3"
    private static let peopleContainerRaw = "folder:people:v3"
    private static let uploadContainerRaw = "folder:upload:v4"

    private let logger = Logger(subsystem: "com.ralksta.pocketalbum", category: "PhoneDriveService")
    private let defaults: UserDefaults
    private let customContainerURL: URL?
    private let managesSystemDomain: Bool

    private(set) var isEnabled: Bool
    private(set) var uploadEnabled: Bool
    private(set) var uploadFoldersAsAlbums: Bool
    private(set) var maxPeopleCount: Int
    private(set) var needsFilesEnable: Bool = false
    private(set) var statusText: String = "Nicht aktiv"
    private(set) var lastError: String?
    private(set) var isBusy: Bool = false
    private(set) var lastSyncedConfig: FileProviderSharedConfig?

    @ObservationIgnored private weak var lastConnection: ConnectionManager?
    @ObservationIgnored private var lastChange: Task<Void, Never>?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var activeObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = AppEnvironment.defaults,
        containerDirectoryURL: URL? = nil,
        managesSystemDomain: Bool? = nil
    ) {
        self.defaults = defaults
        self.customContainerURL = containerDirectoryURL
        self.managesSystemDomain = managesSystemDomain ?? !AppEnvironment.isRunningTests

        self.isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) == nil
            ? true
            : defaults.bool(forKey: Self.enabledDefaultsKey)
        self.uploadEnabled = defaults.object(forKey: Self.uploadEnabledDefaultsKey) == nil
            ? true
            : defaults.bool(forKey: Self.uploadEnabledDefaultsKey)
        self.uploadFoldersAsAlbums = defaults.object(forKey: Self.uploadFoldersAsAlbumsDefaultsKey) == nil
            ? false
            : defaults.bool(forKey: Self.uploadFoldersAsAlbumsDefaultsKey)
        self.maxPeopleCount = defaults.object(forKey: Self.maxPeopleDefaultsKey) == nil
            ? 30
            : defaults.integer(forKey: Self.maxPeopleDefaultsKey)
    }

    deinit {
        wakeTask?.cancel()
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    // MARK: - Öffentliche Aktionen

    func enable() async {
        await inTurn {
            self.isEnabled = true
            self.defaults.set(true, forKey: Self.enabledDefaultsKey)
            self.lastError = nil
            await self.performSync(connection: self.lastConnection, settingsChanged: true, forceRecreate: false)
        }.value
    }

    func enable(connection: ConnectionManager) async {
        lastConnection = connection
        await enable()
    }

    func disable() async {
        await inTurn {
            self.isEnabled = false
            self.defaults.set(false, forKey: Self.enabledDefaultsKey)
            self.lastError = nil
            await self.performSync(connection: self.lastConnection, settingsChanged: true, forceRecreate: false)
        }.value
    }

    func setEnabled(_ enabled: Bool, connection: ConnectionManager) async {
        lastConnection = connection
        if enabled {
            await enable()
        } else {
            await disable()
        }
    }

    func setUploadEnabled(_ enabled: Bool, connection: ConnectionManager) async {
        lastConnection = connection
        await inTurn {
            self.uploadEnabled = enabled
            self.defaults.set(enabled, forKey: Self.uploadEnabledDefaultsKey)
            self.lastError = nil
            await self.performSync(connection: connection, settingsChanged: true, forceRecreate: false)
        }.value
    }

    func setUploadFoldersAsAlbums(_ enabled: Bool, connection: ConnectionManager) async {
        lastConnection = connection
        await inTurn {
            self.uploadFoldersAsAlbums = enabled
            self.defaults.set(enabled, forKey: Self.uploadFoldersAsAlbumsDefaultsKey)
            self.lastError = nil
            await self.performSync(connection: connection, settingsChanged: true, forceRecreate: false)
        }.value
    }

    func setMaxPeopleCount(_ count: Int, connection: ConnectionManager) async {
        lastConnection = connection
        await inTurn {
            self.maxPeopleCount = count
            self.defaults.set(count, forKey: Self.maxPeopleDefaultsKey)
            self.lastError = nil
            await self.performSync(connection: connection, settingsChanged: true, forceRecreate: false)
        }.value
    }

    /// Synchronisiert die aktuelle Verbindungskonfiguration in den App-Group-Container
    /// (`group.com.ralksta.pocketalbum`) und bringt die iOS File-Provider-Domain auf Stand.
    func syncConfiguration(connection: ConnectionManager) async {
        lastConnection = connection
        await inTurn {
            await self.performSync(connection: connection, settingsChanged: false, forceRecreate: false)
        }.value
    }

    /// Direkte Konfigurations-Synchronisation für Tests und Entkopplung ohne laufende `ConnectionManager`-Instanz.
    @discardableResult
    func syncConfiguration(
        serverURL: String,
        externalServerURL: String? = nil,
        activeServerURL: String? = nil,
        apiKey: String,
        sessionToken: String? = nil,
        trustedCertificateSHA256: String? = nil,
        isConnected: Bool = true,
        settingsChanged: Bool = false
    ) async -> FileProviderSharedConfig? {
        await inTurn {
            await self.performSyncWithValues(
                rawServerURL: serverURL,
                rawExternalURL: externalServerURL,
                activeURLString: activeServerURL,
                apiKey: apiKey,
                sessionToken: sessionToken,
                explicitTrustedSHA256: trustedCertificateSHA256,
                isConnected: isConnected,
                settingsChanged: settingsChanged,
                forceRecreate: false
            )
        }.value
        return lastSyncedConfig
    }

    func refreshDomain(connection: ConnectionManager) async {
        lastConnection = connection
        await inTurn {
            self.clearMetadataCacheIfPresent()
            await self.performSync(connection: connection, settingsChanged: true, forceRecreate: false)
        }.value
    }

    func removeOnDisconnect() async {
        await inTurn {
            self.stopWakeLoop()
            let container = self.resolvedContainerURL()
            FileProviderSharedConfigStore.clear(in: container)
            self.defaults.removeObject(forKey: Self.accountKeyDefaultsKey)
            self.lastSyncedConfig = nil
            if self.managesSystemDomain {
                await self.removeDomainIfPresent()
            }
            self.needsFilesEnable = false
            self.lastError = nil
            self.statusText = "Nicht angemeldet"
        }.value
    }

    func refreshDomainStatus() async {
        guard managesSystemDomain else { return }
        let existing = try? await NSFileProviderManager.domains()
        if let registered = existing?.first(where: { $0.identifier == Self.domainIdentifier }) {
            needsFilesEnable = !registered.userEnabled
            if !registered.userEnabled {
                statusText = "In der Dateien-App noch deaktiviert"
            } else if isEnabled {
                statusText = "Aktiv (Dateien → Durchsuchen → Immich)"
            }
        } else {
            needsFilesEnable = false
            if !isEnabled {
                statusText = "Deaktiviert"
            }
        }
    }

    func showInFiles() async {
        guard managesSystemDomain else { return }
        let fallbackURL = URL(string: "shareddocuments://")!

        if let manager = NSFileProviderManager(for: makeDomain()),
           let rootURL = try? await manager.getUserVisibleURL(for: .rootContainer) {
            var components = URLComponents(url: rootURL, resolvingAgainstBaseURL: false)
            components?.scheme = "shareddocuments"
            if let targetURL = components?.url, await UIApplication.shared.open(targetURL) {
                lastError = nil
                return
            }
        }

        let opened = await UIApplication.shared.open(fallbackURL)
        if opened {
            lastError = nil
        } else {
            lastError = "Die Dateien-App konnte nicht geöffnet werden."
        }
    }

    /// Zählt Elemente im ausstehenden Upload-Satz der iOS-File-Provider-Domain.
    func filesWaitingInUpload() async -> Int {
        guard managesSystemDomain, isEnabled, let manager = NSFileProviderManager(for: makeDomain()) else {
            return 0
        }
        let enumerator = manager.enumeratorForPendingItems()
        defer { enumerator.invalidate() }
        return await PendingUploadCounter(enumerator: enumerator).count()
    }

    // MARK: - Reine Konfigurations-Helfer (testbar)

    static func buildSharedConfig(
        serverURL: String,
        externalServerURL: String?,
        activeServerURL: String?,
        apiKey: String,
        sessionToken: String?,
        maxPeopleCount: Int,
        uploadEnabled: Bool,
        uploadFoldersAsAlbums: Bool,
        trustedCertificateSHA256: String?
    ) -> FileProviderSharedConfig? {
        let trimmedServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = sessionToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedToken = (trimmedToken?.isEmpty == false) ? trimmedToken : nil

        let hasCredential = !trimmedAPIKey.isEmpty || normalizedToken != nil
        guard !trimmedServer.isEmpty, hasCredential else {
            return nil
        }

        let trimmedExternal = externalServerURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedExternal = (trimmedExternal?.isEmpty == false) ? trimmedExternal : nil
        let trimmedActive = activeServerURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedActive = (trimmedActive?.isEmpty == false) ? trimmedActive : nil

        let trustedByOrigin = lookupTrustedCertificatesByOrigin(
            activeURL: normalizedActive,
            primaryURL: trimmedServer,
            externalURL: normalizedExternal,
            explicitSHA256: trustedCertificateSHA256
        )
        let resolvedTrust = trustedCertificateSHA256
            ?? lookupTrustedCertificateSHA256(
                activeURL: normalizedActive,
                primaryURL: trimmedServer,
                externalURL: normalizedExternal
            )

        return FileProviderSharedConfig(
            serverURL: trimmedServer,
            externalServerURL: normalizedExternal,
            activeServerURL: normalizedActive,
            apiKey: trimmedAPIKey,
            updatedAt: Date(),
            maxPeopleCount: maxPeopleCount,
            hostThumbnailCachePath: nil,
            uploadEnabled: uploadEnabled,
            uploadFoldersAsAlbums: uploadFoldersAsAlbums,
            webLinksEnabled: false,
            trustedCertificateSHA256: resolvedTrust,
            trustedCertificatesByOrigin: trustedByOrigin.isEmpty ? nil : trustedByOrigin,
            sessionToken: normalizedToken
        )
    }

    static func lookupTrustedCertificatesByOrigin(
        activeURL: String?,
        primaryURL: String,
        externalURL: String?,
        explicitSHA256: String? = nil
    ) -> [String: String] {
        var result: [String: String] = [:]
        var dict: [String: String] = [:]
        if let jsonString = KeychainStore.read(key: ServerTrust.storeKey),
           let data = jsonString.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            dict = decoded
        }

        for raw in [activeURL, primaryURL, externalURL] {
            guard let raw,
                  let url = FileProviderSharedConfig.normalizeServerURL(raw),
                  let origin = ServerTrust.origin(url) else { continue }
            if let explicit = explicitSHA256, let norm = OriginCertificatePinning.normalizeSHA256(explicit) {
                result[origin] = norm
            } else if let pinned = ServerTrust.certificate(for: url),
                      let norm = OriginCertificatePinning.normalizeSHA256(pinned) {
                result[origin] = norm
            } else if let found = dict[origin],
                      let norm = OriginCertificatePinning.normalizeSHA256(found) {
                result[origin] = norm
            }
        }
        return result
    }

    static func lookupTrustedCertificateSHA256(
        activeURL: String?,
        primaryURL: String,
        externalURL: String?
    ) -> String? {
        for raw in [activeURL, primaryURL, externalURL] {
            guard let raw,
                  let url = FileProviderSharedConfig.normalizeServerURL(raw) else { continue }
            if let pinned = ServerTrust.certificate(for: url), !pinned.isEmpty {
                return pinned
            }
        }

        guard let jsonString = KeychainStore.read(key: ServerTrust.storeKey),
              let data = jsonString.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return nil
        }
        for raw in [activeURL, primaryURL, externalURL] {
            guard let raw,
                  let url = FileProviderSharedConfig.normalizeServerURL(raw),
                  let origin = ServerTrust.origin(url),
                  let found = dict[origin],
                  !found.isEmpty else {
                continue
            }
            return found
        }
        return nil
    }

    func resolvedContainerURL(fileManager: FileManager = .default) -> URL? {
        if let customContainerURL {
            try? fileManager.createDirectory(at: customContainerURL, withIntermediateDirectories: true)
            return customContainerURL
        }
        if let plistURL = FileProviderSharedConfigStore.containerURL(fileManager: fileManager) {
            return plistURL
        }
        guard let groupURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupIdentifier) else {
            return nil
        }
        try? fileManager.createDirectory(at: groupURL, withIntermediateDirectories: true)
        return groupURL
    }

    // MARK: - Serialisierte Lebenszyklus-Queue

    @discardableResult
    private func inTurn(_ change: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastChange
        let next = Task { @MainActor in
            await previous?.value
            await change()
        }
        lastChange = next
        return next
    }

    private func performSync(
        connection: ConnectionManager?,
        settingsChanged: Bool,
        forceRecreate: Bool
    ) async {
        let rawServerURL = KeychainStore.read(key: "serverURL") ?? ""
        let rawExternalURL = KeychainStore.read(key: "externalServerURL")
        let apiKey = KeychainStore.read(key: "apiKey") ?? ""
        let sessionToken = connection?.sessionToken ?? KeychainStore.read(key: "sessionToken")
        let activeURLString = connection?.apiClient?.baseURL.absoluteString
        let isConnected = connection?.state.isConnected ?? false

        await performSyncWithValues(
            rawServerURL: rawServerURL,
            rawExternalURL: rawExternalURL,
            activeURLString: activeURLString,
            apiKey: apiKey,
            sessionToken: sessionToken,
            explicitTrustedSHA256: nil,
            isConnected: isConnected,
            settingsChanged: settingsChanged,
            forceRecreate: forceRecreate
        )
    }

    private func performSyncWithValues(
        rawServerURL: String,
        rawExternalURL: String?,
        activeURLString: String?,
        apiKey: String,
        sessionToken: String?,
        explicitTrustedSHA256: String?,
        isConnected: Bool,
        settingsChanged: Bool,
        forceRecreate: Bool
    ) async {
        isBusy = true
        defer { isBusy = false }

        guard let config = Self.buildSharedConfig(
            serverURL: rawServerURL,
            externalServerURL: rawExternalURL,
            activeServerURL: activeURLString,
            apiKey: apiKey,
            sessionToken: sessionToken,
            maxPeopleCount: maxPeopleCount,
            uploadEnabled: uploadEnabled,
            uploadFoldersAsAlbums: uploadFoldersAsAlbums,
            trustedCertificateSHA256: explicitTrustedSHA256
        ) else {
            stopWakeLoop()
            FileProviderSharedConfigStore.clear(in: resolvedContainerURL())
            defaults.removeObject(forKey: Self.accountKeyDefaultsKey)
            lastSyncedConfig = nil
            if managesSystemDomain {
                await removeDomainIfPresent()
            }
            needsFilesEnable = false
            lastError = nil
            statusText = "Nicht angemeldet"
            return
        }

        if let containerURL = resolvedContainerURL() {
            do {
                try FileProviderSharedConfigStore.save(config, to: containerURL)
                lastSyncedConfig = config
            } catch {
                logger.error("App-Group-Konfiguration fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                lastError = "App-Group-Konfiguration konnte nicht gespeichert werden: \(error.localizedDescription)"
                statusText = "Konfigurationsfehler"
                return
            }
        } else {
            lastSyncedConfig = config
            if managesSystemDomain {
                lastError = "App-Group-Container (\(Self.appGroupIdentifier)) nicht verfügbar."
                statusText = "Konfigurationsfehler"
                return
            }
        }

        guard isEnabled else {
            stopWakeLoop()
            if managesSystemDomain {
                await removeDomainIfPresent()
            }
            needsFilesEnable = false
            lastError = nil
            statusText = "Deaktiviert"
            return
        }

        let currentDigest = Self.accountDigest(
            serverURL: config.serverURL,
            apiKey: config.apiKey,
            sessionToken: config.sessionToken
        )
        let previousDigest = defaults.string(forKey: Self.accountKeyDefaultsKey)
        let accountChanged = previousDigest != nil && previousDigest != currentDigest
        defaults.set(currentDigest, forKey: Self.accountKeyDefaultsKey)

        guard managesSystemDomain else {
            lastError = nil
            statusText = "Aktiv (Testmodus)"
            return
        }

        await registerOrUpdateDomain(
            accountChanged: accountChanged,
            settingsChanged: settingsChanged,
            forceRecreate: forceRecreate,
            isConnected: isConnected
        )
        startWakeLoopIfNeeded()
    }

    // MARK: - Domain-Registrierung

    private func makeDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: Self.domainIdentifier,
            displayName: Self.domainDisplayName
        )
        domain.supportsSyncingTrash = false
        return domain
    }

    private func registerOrUpdateDomain(
        accountChanged: Bool,
        settingsChanged: Bool,
        forceRecreate: Bool,
        isConnected: Bool
    ) async {
        let domain = makeDomain()

        do {
            let existing = try await NSFileProviderManager.domains()
            let alreadyRegistered = existing.contains { $0.identifier == Self.domainIdentifier }
            let savedSchema = defaults.integer(forKey: Self.schemaVersionDefaultsKey)
            let savedFormat = defaults.string(forKey: Self.itemFormatDefaultsKey)
            let schemaChanged = savedSchema > 0 && savedSchema < Self.currentSchemaVersion
            let formatChanged = savedFormat != nil && savedFormat != Self.currentItemFormatTag

            let needsRecreate = alreadyRegistered && (forceRecreate || accountChanged || schemaChanged)

            if needsRecreate {
                clearMetadataCacheIfPresent()
                _ = try? await NSFileProviderManager.remove(domain, mode: .removeAll)
                try await NSFileProviderManager.add(domain)
                logger.info("iOS File-Provider-Domain neu angelegt (Schema v\(Self.currentSchemaVersion)).")
            } else {
                try await NSFileProviderManager.add(domain)
                if !alreadyRegistered {
                    logger.info("iOS File-Provider-Domain „Immich“ registriert.")
                }
            }

            defaults.set(Self.currentSchemaVersion, forKey: Self.schemaVersionDefaultsKey)
            defaults.set(Self.currentItemFormatTag, forKey: Self.itemFormatDefaultsKey)

            if let manager = NSFileProviderManager(for: domain) {
                if isConnected {
                    try? await manager.signalErrorResolved(NSFileProviderError(.serverUnreachable))
                }
                if !needsRecreate && alreadyRegistered && (settingsChanged || formatChanged) {
                    try? await manager.reimportItems(below: .rootContainer)
                }
                try? await manager.signalEnumerator(for: .workingSet)
                if settingsChanged || !alreadyRegistered || needsRecreate || formatChanged {
                    try? await manager.signalEnumerator(for: .rootContainer)
                    try? await manager.signalEnumerator(for: NSFileProviderItemIdentifier(Self.peopleContainerRaw))
                    try? await manager.signalEnumerator(for: NSFileProviderItemIdentifier(Self.recentContainerRaw))
                    try? await manager.signalEnumerator(for: NSFileProviderItemIdentifier(Self.uploadContainerRaw))
                }
            }

            lastError = nil
            statusText = "Aktiv (Dateien → Durchsuchen → Immich)"
            await refreshDomainStatus()
        } catch {
            logger.error("Registrierung der iOS-File-Provider-Domain fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
            lastError = "Dateien-Integration konnte nicht aktiviert werden: \(error.localizedDescription)"
            statusText = "Fehler bei Registrierung"
        }
    }

    private func removeDomainIfPresent() async {
        do {
            let existing = try await NSFileProviderManager.domains()
            guard let domain = existing.first(where: { $0.identifier == Self.domainIdentifier }) else {
                return
            }
            _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
            logger.info("iOS File-Provider-Domain „Immich“ entfernt.")
        } catch {
            logger.error("Fehler beim Entfernen der File-Provider-Domain: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
        }
    }

    private func clearMetadataCacheIfPresent() {
        guard let container = resolvedContainerURL() else { return }
        let fm = FileManager.default
        let files = [
            FileProviderSharedConfigStore.metadataCacheFileName,
            FileProviderSharedConfigStore.nameStoreFileName,
            FileProviderSharedConfigStore.uploadStateFileName,
        ]
        for file in files {
            try? fm.removeItem(at: container.appendingPathComponent(file, isDirectory: false))
        }
    }

    private func startWakeLoopIfNeeded() {
        guard managesSystemDomain, isEnabled else { return }

        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isEnabled else { return }
                    Task { await self.wakeExtension() }
                }
            }
        }

        guard wakeTask == nil else { return }
        wakeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.wakeInterval)
                guard !Task.isCancelled, let self, self.isEnabled else { break }
                await self.wakeExtension()
            }
        }
    }

    private func stopWakeLoop() {
        wakeTask?.cancel()
        wakeTask = nil
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
    }

    private func wakeExtension() async {
        guard managesSystemDomain, isEnabled else { return }
        await refreshDomainStatus()
        guard let manager = NSFileProviderManager(for: makeDomain()) else { return }
        if lastConnection?.state.isConnected == true {
            try? await manager.signalErrorResolved(NSFileProviderError(.serverUnreachable))
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    private static func accountDigest(serverURL: String, apiKey: String, sessionToken: String?) -> String {
        let tokenPart = apiKey.isEmpty ? (sessionToken ?? "") : apiKey
        let digest = SHA256.hash(data: Data("\(serverURL)|\(tokenPart)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Pending-Upload-Zähler

private final class PendingUploadCounter: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private static let patience: Duration = .seconds(5)

    private let enumerator: NSFileProviderPendingSetEnumerator
    private let lock = NSLock()
    private var fileCount = 0
    private var continuation: CheckedContinuation<Int, Never>?

    init(enumerator: NSFileProviderPendingSetEnumerator) {
        self.enumerator = enumerator
    }

    func count() async -> Int {
        await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()

            let initialPage = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
            enumerator.enumerateItems(for: self, startingAt: initialPage)

            Task {
                try? await Task.sleep(for: Self.patience)
                self.finish(counted: false)
            }
        }
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItemProtocol]) {
        let files = updatedItems.filter { item in
            let type = item.contentType ?? nil
            return !(type?.conforms(to: .folder) ?? false)
        }.count
        lock.lock()
        fileCount += files
        lock.unlock()
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        if let nextPage {
            enumerator.enumerateItems(for: self, startingAt: nextPage)
        } else {
            finish(counted: true)
        }
    }

    func finishEnumeratingWithError(_ error: Error) {
        finish(counted: false)
    }

    private func finish(counted: Bool) {
        lock.lock()
        let result = counted ? fileCount : 0
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: result)
    }
}
