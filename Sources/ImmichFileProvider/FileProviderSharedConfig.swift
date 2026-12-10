import Foundation
import os

/// Gemeinsame Verbindungskonfiguration, die `ImmichMac` in den App-Group-Container
/// schreibt und die `ImmichFileProvider`-Extension dort liest.
///
/// Bewusst ohne `SwiftData` und ohne `UserDefaults.standard`: Die Datenbank der Haupt-App
/// verlangt exklusiven Schreibzugriff (Single-Instance-Guard in `ImmichMacApp`), während
/// die JSON-Datei atomar geschrieben und von beiden Prozessen sicher gelesen werden kann.
struct FileProviderSharedConfig: Codable, Sendable, Equatable {
    let serverURL: String
    let externalServerURL: String?
    let activeServerURL: String?
    let apiKey: String
    let updatedAt: Date
    var maxPeopleCount: Int?
    var hostThumbnailCachePath: String?
    var uploadEnabled: Bool?
    var uploadFoldersAsAlbums: Bool?
    var webLinksEnabled: Bool?
    var trustedCertificateSHA256: String?
    var trustedCertificatesByOrigin: [String: String]?
    var sessionToken: String?

    init(
        serverURL: String,
        externalServerURL: String?,
        activeServerURL: String?,
        apiKey: String,
        updatedAt: Date,
        maxPeopleCount: Int? = nil,
        hostThumbnailCachePath: String? = nil,
        uploadEnabled: Bool? = nil,
        uploadFoldersAsAlbums: Bool? = nil,
        webLinksEnabled: Bool? = nil,
        trustedCertificateSHA256: String? = nil,
        trustedCertificatesByOrigin: [String: String]? = nil,
        sessionToken: String? = nil
    ) {
        self.serverURL = serverURL
        self.externalServerURL = externalServerURL
        self.activeServerURL = activeServerURL
        self.apiKey = apiKey
        self.updatedAt = updatedAt
        self.maxPeopleCount = maxPeopleCount
        self.hostThumbnailCachePath = hostThumbnailCachePath
        self.uploadEnabled = uploadEnabled
        self.uploadFoldersAsAlbums = uploadFoldersAsAlbums
        self.webLinksEnabled = webLinksEnabled
        self.trustedCertificateSHA256 = trustedCertificateSHA256
        self.trustedCertificatesByOrigin = trustedCertificatesByOrigin
        self.sessionToken = sessionToken
    }

    /// Liefert alle gepinnten Zertifikat-Fingerabdrücke streng gebunden an `host:port`.
    /// Ein veralteter, einzelner `trustedCertificateSHA256` wird ausschließlich an die
    /// eigenen `candidateBaseURLs` gebunden (niemals host-agnostisch akzeptiert).
    func resolvedTrustedCertificatesByOrigin() -> [String: String] {
        var resolved: [String: String] = [:]
        if let byOrigin = trustedCertificatesByOrigin {
            for (origin, fp) in byOrigin {
                let key = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty, let norm = OriginCertificatePinning.normalizeSHA256(fp) {
                    resolved[key] = norm
                }
            }
        }
        if resolved.isEmpty,
           let legacy = trustedCertificateSHA256,
           let norm = OriginCertificatePinning.normalizeSHA256(legacy) {
            for url in candidateBaseURLs {
                if let origin = OriginCertificatePinning.origin(for: url) {
                    resolved[origin] = norm
                }
            }
        }
        return resolved
    }

    /// Liefert die geordnete, deduplizierte Liste erreichbarer Basis-URLs
    /// (`activeServerURL` zuerst, danach `serverURL`, danach `externalServerURL`).
    var candidateBaseURLs: [URL] {
        var urls: [URL] = []
        var seen = Set<String>()

        for raw in [activeServerURL, serverURL, externalServerURL] {
            guard let raw, let normalized = Self.normalizeServerURL(raw) else { continue }
            let key = normalized.absoluteString.lowercased()
            if seen.insert(key).inserted {
                urls.append(normalized)
            }
        }
        return urls
    }

    static func normalizeServerURL(_ raw: String) -> URL? {
        ServerURLNormalizer.normalizeServerURL(raw)
    }
}

/// Liest und schreibt `fileprovider_config.json` im gemeinsamen App-Group-Container.
enum FileProviderSharedConfigStore {
    static let configFileName = "fileprovider_config.json"
    static let metadataCacheFileName = "fp_metadata_cache.json"
    static let nameStoreFileName = "fp_names.json"
    static let uploadStateFileName = "fp_upload_state.json"

    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderConfig")

    /// Ermittelt den team-präfixten App-Group-Identifier zur Laufzeit aus `Info.plist`.
    /// So steht weder die Team-ID noch ein fester Gruppenname hart im Swift-Code.
    static var appGroupIdentifier: String? {
        if let direct = Bundle.main.object(forInfoDictionaryKey: "ImmichFileProviderDocumentGroup") as? String,
           isValidGroupIdentifier(direct) {
            return direct
        }
        if let ext = Bundle.main.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
           let extGroup = ext["NSExtensionFileProviderDocumentGroup"] as? String,
           isValidGroupIdentifier(extGroup) {
            return extGroup
        }
        return nil
    }

    private static func isValidGroupIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("$(")
    }

    /// Liefert das App-Group-Container-Verzeichnis für Host-App und Extension.
    static func containerURL(fileManager: FileManager = .default) -> URL? {
        guard let groupId = appGroupIdentifier else { return nil }
        guard let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupId) else {
            return nil
        }
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func configFileURL(in directoryURL: URL? = containerURL()) -> URL? {
        directoryURL?.appendingPathComponent(configFileName, isDirectory: false)
    }

    static func thumbnailCacheDirectoryURL(
        in directoryURL: URL? = containerURL(),
        fileManager: FileManager = .default
    ) -> URL? {
        guard let base = directoryURL else { return nil }
        let dir = base.appendingPathComponent("Thumbnails", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func load(from directoryURL: URL? = containerURL()) -> FileProviderSharedConfig? {
        guard let fileURL = configFileURL(in: directoryURL),
              let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(FileProviderSharedConfig.self, from: data)
    }

    static func save(_ config: FileProviderSharedConfig, to directoryURL: URL? = containerURL()) throws {
        guard let directoryURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let fileURL = directoryURL.appendingPathComponent(configFileName, isDirectory: false)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(config)

        try ProtectedFileWriter.writeProtected(data, to: fileURL)
        logger.debug("FileProviderSharedConfig gespeichert (\(config.serverURL, privacy: .public))")
    }

    static func clear(in directoryURL: URL? = containerURL()) {
        guard let directoryURL else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: directoryURL.appendingPathComponent(configFileName, isDirectory: false))
        try? fm.removeItem(at: directoryURL.appendingPathComponent(metadataCacheFileName, isDirectory: false))
        try? fm.removeItem(at: directoryURL.appendingPathComponent(nameStoreFileName, isDirectory: false))
        try? fm.removeItem(at: directoryURL.appendingPathComponent(uploadStateFileName, isDirectory: false))
        try? fm.removeItem(at: directoryURL.appendingPathComponent("Thumbnails", isDirectory: true))
        logger.debug("FileProviderSharedConfig geleert")
    }
}
