import CryptoKit
import FileProvider
import Foundation
import Security
import os

// MARK: - Fehler-Typen & Mapping

enum FPAPIError: Error {
    case missingConfiguration
    case notAuthenticated
    case notFound
    case invalidURL
    case invalidResponse
    case httpError(Int)
}

enum ImmichFPErrorMapper {
    static func map(_ error: Error) -> NSError {
        if error is CancellationError {
            return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
            }
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue,
                userInfo: [NSUnderlyingErrorKey: urlError]
            )
        }
        if let fpError = error as? FPAPIError {
            switch fpError {
            case .missingConfiguration, .notAuthenticated:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.notAuthenticated.rawValue
                )
            case .notFound:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.noSuchItem.rawValue
                )
            case .invalidURL, .invalidResponse:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.serverUnreachable.rawValue
                )
            case .httpError(let status):
                if status == 401 || status == 403 {
                    return NSError(
                        domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.notAuthenticated.rawValue
                    )
                }
                if status == 404 {
                    return NSError(
                        domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.noSuchItem.rawValue
                    )
                }
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.serverUnreachable.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: "Immich Server antwortete mit HTTP \(status)"]
                )
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSFileProviderErrorDomain || nsError.domain == NSCocoaErrorDomain {
            return nsError
        }
        return NSError(
            domain: NSCocoaErrorDomain,
            code: NSXPCConnectionReplyInvalid,
            userInfo: [NSUnderlyingErrorKey: error]
        )
    }
}

// MARK: - Strukturierte Suche (Immich v3.2+)

private enum FPNullable<Value: Encodable & Sendable>: Encodable, Sendable {
    case null
    case value(Value)

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .value(let val):
            try container.encode(val)
        }
    }
}

private struct FPStringCondition: Encodable, Sendable {
    var eq: FPNullable<String>?
    var `in`: [String]?
    var gte: String?
    var lt: String?

    static var isNull: Self { Self(eq: .null) }
    static func oneOf(_ values: [String]) -> Self { Self(in: values) }
    static func between(_ start: String, and end: String) -> Self { Self(gte: start, lt: end) }
}

private struct FPBoolCondition: Encodable, Sendable {
    var eq: Bool
}

private struct FPIdsCondition: Encodable, Sendable {
    var any: [String]
}

private struct FPSearchFilter: Encodable, Sendable {
    var visibility: FPStringCondition?
    var isFavorite: FPBoolCondition?
    var trashedAt: FPStringCondition?
    var takenAt: FPStringCondition?
    var personIds: FPIdsCondition?
    var albumIds: FPIdsCondition?
}

private struct FPSearchOrder: Encodable, Sendable {
    let field: String
    let direction: String
}

private struct FPSearchMetadataBody: Encodable, Sendable {
    let filter: FPSearchFilter
    let orderBy: FPSearchOrder?
    let cursor: String?
    let size: Int
    let withExif: Bool
}

private struct FPSearchResponseDTO: Decodable, Sendable {
    struct PageDTO: Decodable, Sendable {
        let items: [FPAssetDTO]?
        let nextCursor: String?
    }
    let assets: PageDTO
}

// MARK: - Authentifizierung

private struct FPAuthCredential: Sendable {
    let apiKey: String
    let sessionToken: String?

    func apply(to request: inout URLRequest) {
        if !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        } else if let sessionToken, !sessionToken.isEmpty {
            request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        }
    }
}

// MARK: - REST-Client für die FileProvider-Extension

actor ImmichFileProviderAPIClient: ImmichFileProviderUploading {
    static let shared = ImmichFileProviderAPIClient()

    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderAPI")

    private let trustDelegate = SecureSessionDelegate()
    private let session: URLSession
    private let downloadSession: URLSession
    private let uploadSession: URLSession
    private let thumbnailCache: ImmichFileProviderThumbnailCache
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    private var cachedConfig: FileProviderSharedConfig?
    private var preferredBaseURL: URL?
    private var cachedMediaTypes: (types: FPMediaTypes, fetchedAt: Date)?

    init(thumbnailCache: ImmichFileProviderThumbnailCache = .shared) {
        self.thumbnailCache = thumbnailCache
        let metadataConfig = URLSessionConfiguration.default
        metadataConfig.timeoutIntervalForRequest = 15
        metadataConfig.timeoutIntervalForResource = 60
        metadataConfig.waitsForConnectivity = false
        self.session = URLSession(configuration: metadataConfig, delegate: trustDelegate, delegateQueue: nil)

        let dlConfig = URLSessionConfiguration.default
        dlConfig.timeoutIntervalForRequest = 45
        dlConfig.timeoutIntervalForResource = 600
        dlConfig.waitsForConnectivity = false
        self.downloadSession = URLSession(configuration: dlConfig, delegate: trustDelegate, delegateQueue: nil)

        let upConfig = URLSessionConfiguration.default
        upConfig.timeoutIntervalForRequest = 60
        upConfig.timeoutIntervalForResource = 1800
        upConfig.waitsForConnectivity = false
        self.uploadSession = URLSession(configuration: upConfig, delegate: trustDelegate, delegateQueue: nil)
    }

    // MARK: - Konfiguration & Dual-URL-Failover

    func currentConfig() -> FileProviderSharedConfig? {
        reloadConfigIfNeeded()
    }

    func currentConfigUpdatedAt() -> Date? {
        reloadConfigIfNeeded()?.updatedAt
    }

    func currentMaxPeopleCount() -> Int {
        reloadConfigIfNeeded()?.maxPeopleCount ?? 30
    }

    func currentUploadEnabled() -> Bool {
        reloadConfigIfNeeded()?.uploadEnabled == true
    }

    func currentWebLinksEnabled() -> Bool {
        reloadConfigIfNeeded()?.webLinksEnabled != false
    }

    func currentSyncState() -> (timestamp: TimeInterval, maxPeopleCount: Int, uploadEnabled: Bool, webLinksEnabled: Bool) {
        let cfg = reloadConfigIfNeeded()
        return (
            cfg?.updatedAt.timeIntervalSince1970 ?? 0,
            cfg?.maxPeopleCount ?? 30,
            cfg?.uploadEnabled == true,
            cfg?.webLinksEnabled != false
        )
    }

    private func reloadConfigIfNeeded() -> FileProviderSharedConfig? {
        guard let diskConfig = FileProviderSharedConfigStore.load(),
              (!diskConfig.apiKey.isEmpty || !(diskConfig.sessionToken ?? "").isEmpty),
              !diskConfig.candidateBaseURLs.isEmpty else {
            ImmichFileProviderMetadataCache.shared.syncWithConfig(nil)
            trustDelegate.updatePinsByOrigin([:])
            cachedConfig = nil
            preferredBaseURL = nil
            return nil
        }
        ImmichFileProviderMetadataCache.shared.syncWithConfig(diskConfig)
        trustDelegate.updatePinsByOrigin(diskConfig.resolvedTrustedCertificatesByOrigin())
        if cachedConfig != diskConfig {
            cachedConfig = diskConfig
            preferredBaseURL = nil
        }
        return diskConfig
    }

    private func orderedRoutes() throws -> (urls: [URL], credential: FPAuthCredential) {
        guard let config = reloadConfigIfNeeded() else {
            throw FPAPIError.missingConfiguration
        }
        var candidates = config.candidateBaseURLs
        guard !candidates.isEmpty else {
            throw FPAPIError.missingConfiguration
        }
        if let preferredBaseURL,
           let index = candidates.firstIndex(of: preferredBaseURL),
           index > 0 {
            candidates.remove(at: index)
            candidates.insert(preferredBaseURL, at: 0)
        }
        let credential = FPAuthCredential(apiKey: config.apiKey, sessionToken: config.sessionToken)
        return (candidates, credential)
    }

    private func performWithFailover<T: Sendable>(
        _ operation: @Sendable (URL, FPAuthCredential) async throws -> T
    ) async throws -> T {
        let (urls, credential) = try orderedRoutes()
        var lastError: Error = FPAPIError.missingConfiguration

        for baseURL in urls {
            try Task.checkCancellation()
            do {
                let result = try await operation(baseURL, credential)
                preferredBaseURL = baseURL
                return result
            } catch let error as URLError where error.code != .cancelled {
                Self.logger.debug("Route \(baseURL.absoluteString, privacy: .public) nicht erreichbar: \(error.localizedDescription, privacy: .public)")
                lastError = error
                continue
            } catch {
                throw error
            }
        }
        throw lastError
    }

    private func executeDataRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FPAPIError.invalidResponse
        }
        switch http.statusCode {
        case 200...299:
            return (data, http)
        case 401, 403:
            throw FPAPIError.notAuthenticated
        case 404:
            throw FPAPIError.notFound
        default:
            throw FPAPIError.httpError(http.statusCode)
        }
    }

    // MARK: - API-Endpunkte

    func fetchRecentAssets(cursor: String?, size: Int = 200) async throws -> (assets: [FPAssetDTO], nextCursor: String?) {
        let filter = FPSearchFilter(
            visibility: .oneOf(["timeline"]),
            trashedAt: .isNull
        )
        return try await performSearchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchFavoriteAssets(cursor: String?, size: Int = 200) async throws -> (assets: [FPAssetDTO], nextCursor: String?) {
        let filter = FPSearchFilter(
            isFavorite: FPBoolCondition(eq: true),
            trashedAt: .isNull
        )
        return try await performSearchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchAlbums() async throws -> [FPAlbumDTO] {
        try await performWithFailover { baseURL, credential in
            async let own = self.getAlbumsRequest(baseURL: baseURL, credential: credential, sharedOnly: false)
            async let shared = self.getAlbumsRequest(baseURL: baseURL, credential: credential, sharedOnly: true)

            let ownAlbums = try await own
            let sharedAlbums = (try? await shared) ?? []

            var byId: [String: FPAlbumDTO] = [:]
            for album in ownAlbums + sharedAlbums {
                byId[album.id] = album
            }
            return byId.values.sorted {
                $0.albumName.localizedCaseInsensitiveCompare($1.albumName) == .orderedAscending
            }
        }
    }

    private func getAlbumsRequest(baseURL: URL, credential: FPAuthCredential, sharedOnly: Bool) async throws -> [FPAlbumDTO] {
        var url = baseURL.appending(path: "api/albums")
        if sharedOnly {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw FPAPIError.invalidURL
            }
            components.queryItems = [URLQueryItem(name: "isShared", value: "true")]
            guard let built = components.url else { throw FPAPIError.invalidURL }
            url = built
        }
        var request = URLRequest(url: url)
        credential.apply(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await executeDataRequest(request)
        return try jsonDecoder.decode([FPAlbumDTO].self, from: data)
    }

    func fetchAlbumDetail(albumId: String) async throws -> FPAlbumDetailDTO {
        let detail = try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/albums/\(albumId)")
            var request = URLRequest(url: url)
            credential.apply(to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, _) = try await self.executeDataRequest(request)
            return try self.jsonDecoder.decode(FPAlbumDetailDTO.self, from: data)
        }

        if detail.assets.isEmpty, (detail.assetCount ?? 0) > 0 {
            let assets = try await fetchAllAlbumAssetsViaSearch(albumId: albumId)
            return FPAlbumDetailDTO(
                id: detail.id,
                albumName: detail.albumName,
                assetCount: detail.assetCount,
                assets: assets
            )
        }

        let visible = detail.assets.filter { $0.isTrashed != true && $0.visibility != "hidden" }
        return FPAlbumDetailDTO(
            id: detail.id,
            albumName: detail.albumName,
            assetCount: detail.assetCount,
            assets: visible
        )
    }

    private func fetchAllAlbumAssetsViaSearch(albumId: String) async throws -> [FPAssetDTO] {
        var collected: [FPAssetDTO] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            let filter = FPSearchFilter(
                trashedAt: .isNull,
                albumIds: FPIdsCondition(any: [albumId])
            )
            let page = try await performSearchMetadata(filter: filter, cursor: cursor, size: 1000)
            collected.append(contentsOf: page.assets.filter { $0.isTrashed != true && $0.visibility != "hidden" })
            guard let next = page.nextCursor, !next.isEmpty, !page.assets.isEmpty else {
                break
            }
            guard seenCursors.insert(next).inserted else { break }
            cursor = next
        } while true
        return collected
    }

    func fetchPeople() async throws -> [FPPersonDTO] {
        try await performWithFailover { baseURL, credential in
            try Task.checkCancellation()
            guard var components = URLComponents(
                url: baseURL.appending(path: "api/people"),
                resolvingAgainstBaseURL: false
            ) else {
                throw FPAPIError.invalidURL
            }
            components.queryItems = [
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "size", value: "250"),
                URLQueryItem(name: "withHidden", value: "false"),
            ]
            guard let url = components.url else { throw FPAPIError.invalidURL }
            var request = URLRequest(url: url)
            credential.apply(to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            let (data, _) = try await self.executeDataRequest(request)
            let rawPeople: [FPPersonDTO]
            if let wrapped = try? self.jsonDecoder.decode(FPPeopleResponseDTO.self, from: data) {
                rawPeople = wrapped.people
            } else {
                rawPeople = try self.jsonDecoder.decode([FPPersonDTO].self, from: data)
            }
            return rawPeople.filter {
                $0.isHidden != true && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    func fetchPersonAssets(personId: String, cursor: String?, size: Int = 200) async throws -> (assets: [FPAssetDTO], nextCursor: String?) {
        let filter = FPSearchFilter(
            trashedAt: .isNull,
            personIds: FPIdsCondition(any: [personId])
        )
        return try await performSearchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchTimelineBuckets() async throws -> [FPTimelineBucketDTO] {
        try await performWithFailover { baseURL, credential in
            guard var components = URLComponents(
                url: baseURL.appending(path: "api/timeline/buckets"),
                resolvingAgainstBaseURL: false
            ) else {
                throw FPAPIError.invalidURL
            }
            components.queryItems = [
                URLQueryItem(name: "size", value: "MONTH"),
                URLQueryItem(name: "visibility", value: "timeline"),
            ]
            guard let url = components.url else { throw FPAPIError.invalidURL }
            var request = URLRequest(url: url)
            credential.apply(to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            do {
                let (data, _) = try await self.executeDataRequest(request)
                return try self.jsonDecoder.decode([FPTimelineBucketDTO].self, from: data)
            } catch FPAPIError.httpError(400) {
                components.queryItems = [URLQueryItem(name: "size", value: "MONTH")]
                guard let fallbackURL = components.url else { throw FPAPIError.invalidURL }
                var fallbackRequest = URLRequest(url: fallbackURL)
                credential.apply(to: &fallbackRequest)
                fallbackRequest.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, _) = try await self.executeDataRequest(fallbackRequest)
                return try self.jsonDecoder.decode([FPTimelineBucketDTO].self, from: data)
            }
        }
    }

    func fetchMonthAssets(yearMonth: String, cursor: String?, size: Int = 200) async throws -> (assets: [FPAssetDTO], nextCursor: String?) {
        let bounds = Self.monthRangeISO(for: yearMonth)
        let filter = FPSearchFilter(
            visibility: .oneOf(["timeline"]),
            trashedAt: .isNull,
            takenAt: bounds.map { .between($0.start, and: $0.end) }
        )
        return try await performSearchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchAssetDetail(assetId: String) async throws -> FPAssetDTO {
        try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/assets/\(assetId)")
            var request = URLRequest(url: url)
            credential.apply(to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, _) = try await self.executeDataRequest(request)
            return try self.jsonDecoder.decode(FPAssetDTO.self, from: data)
        }
    }

    func fetchThumbnailData(assetId: String, preview: Bool) async throws -> Data {
        if let cached = thumbnailCache.cachedThumbnail(
            assetId: assetId,
            preview: preview,
            config: reloadConfigIfNeeded()
        ) {
            return cached
        }

        let data = try await performWithFailover { baseURL, credential in
            guard var components = URLComponents(
                url: baseURL.appending(path: "api/assets/\(assetId)/thumbnail"),
                resolvingAgainstBaseURL: false
            ) else {
                throw FPAPIError.invalidURL
            }
            components.queryItems = [
                URLQueryItem(name: "size", value: preview ? "preview" : "thumbnail")
            ]
            guard let url = components.url else { throw FPAPIError.invalidURL }
            var request = URLRequest(url: url)
            credential.apply(to: &request)
            let (data, _) = try await self.executeDataRequest(request)
            return data
        }
        thumbnailCache.storeThumbnail(data, assetId: assetId, preview: preview)
        return data
    }

    func downloadOriginal(assetId: String, to destinationURL: URL) async throws -> Int64 {
        try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/assets/\(assetId)/original")
            var request = URLRequest(url: url)
            credential.apply(to: &request)

            let (tempURL, response) = try await self.downloadSession.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: tempURL)
                throw FPAPIError.invalidResponse
            }
            guard (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: tempURL)
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw FPAPIError.notAuthenticated
                }
                if http.statusCode == 404 {
                    throw FPAPIError.notFound
                }
                throw FPAPIError.httpError(http.statusCode)
            }

            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)

            let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return size
        }
    }

    // MARK: - Upload, Media-Types, Trash-Restore & Alben

    func fetchMediaTypes() async -> FPMediaTypes {
        if let cachedMediaTypes,
           Date().timeIntervalSince(cachedMediaTypes.fetchedAt) < 300 {
            return cachedMediaTypes.types
        }
        struct MediaTypesResponse: Decodable {
            let image: [String]?
            let video: [String]?
        }
        do {
            let types = try await performWithFailover { baseURL, credential in
                let url = baseURL.appending(path: "api/server/media-types")
                var request = URLRequest(url: url)
                credential.apply(to: &request)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, _) = try await self.executeDataRequest(request)
                let decoded = try self.jsonDecoder.decode(MediaTypesResponse.self, from: data)
                let combined = FPMediaTypes(
                    imageExtensions: decoded.image ?? [],
                    videoExtensions: decoded.video ?? []
                )
                return combined.extensions.isEmpty ? FPMediaTypes.default : combined
            }
            cachedMediaTypes = (types, Date())
            return types
        } catch {
            return cachedMediaTypes?.types ?? .default
        }
    }

    func bulkUploadCheck(checksumHex: String) async throws -> FPBulkUploadCheckOutcome {
        struct RequestBody: Encodable {
            struct Item: Encodable {
                let id: String
                let checksum: String
            }
            let assets: [Item]
        }
        struct ResponseBody: Decodable {
            struct Result: Decodable {
                let id: String?
                let action: String
                let assetId: String?
                let isTrashed: Bool?
                let reason: String?
            }
            let results: [Result]
        }

        let bodyData = try jsonEncoder.encode(RequestBody(assets: [.init(id: "0", checksum: checksumHex)]))
        return try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/assets/bulk-upload-check")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            credential.apply(to: &request)
            request.httpBody = bodyData

            let (data, _) = try await self.executeDataRequest(request)
            let decoded = try self.jsonDecoder.decode(ResponseBody.self, from: data)
            guard let first = decoded.results.first else {
                throw FPAPIError.invalidResponse
            }
            switch first.action {
            case "accept":
                return .accept
            case "reject":
                if first.reason == "duplicate", let assetId = first.assetId, !assetId.isEmpty {
                    return .duplicate(assetId: assetId, isTrashed: first.isTrashed == true)
                }
                return .rejected(reason: first.reason ?? "rejected")
            default:
                throw FPAPIError.invalidResponse
            }
        }
    }

    func restoreFromTrash(assetIds: [String]) async throws {
        guard !assetIds.isEmpty else { return }
        let bodyData = try JSONSerialization.data(withJSONObject: ["ids": assetIds])
        try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/trash/restore/assets")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            credential.apply(to: &request)
            request.httpBody = bodyData

            let (_, response) = try await self.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw FPAPIError.invalidResponse
            }
            if http.statusCode == 403 {
                throw NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.cannotSynchronize.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: "Die Datei liegt im Papierkorb und konnte mangels Berechtigung nicht wiederhergestellt werden."]
                )
            }
            guard (200...204).contains(http.statusCode) else {
                if http.statusCode == 401 {
                    throw FPAPIError.notAuthenticated
                }
                throw FPAPIError.httpError(http.statusCode)
            }
        }
    }

    func uploadAsset(
        fileURL: URL,
        filename: String,
        checksumHex: String,
        createdAt: Date,
        modifiedAt: Date
    ) async throws -> String {
        struct UploadAnswer: Decodable {
            let id: String
            let status: String?
        }

        let fileSize = (try? ResumableUploadClient.fileSize(at: fileURL)) ?? 0
        let createdAtISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(createdAt)
        let modifiedAtISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(modifiedAt)

        return try await performWithFailover { baseURL, credential in
            if fileSize >= ResumableUploadClient.defaultThresholdBytes,
               !ResumableUploadClient.isKnownUnsupported(baseURL: baseURL) {
                let resumable = ResumableUploadClient(
                    baseURL: baseURL,
                    apiKey: credential.apiKey,
                    sessionToken: credential.sessionToken,
                    session: self.uploadSession
                )
                do {
                    let decoded = try await resumable.uploadFile(
                        fileURL: fileURL,
                        fileName: filename,
                        fileCreatedAt: createdAtISO,
                        fileModifiedAt: modifiedAtISO
                    )
                    return decoded.id
                } catch ResumableUploadError.unsupportedByServer {
                    // Nahtloser Fallback auf klassisches POST /api/assets
                } catch ResumableUploadError.httpError(401, _),
                        ResumableUploadError.httpError(403, _) {
                    throw FPAPIError.notAuthenticated
                } catch ResumableUploadError.httpError(let code, _) {
                    throw FPAPIError.httpError(code)
                }
            }

            let boundary = "Boundary-\(UUID().uuidString)"
            let multipartURL = try Self.writeMultipartUploadFile(
                sourceURL: fileURL,
                filename: filename,
                boundary: boundary,
                createdAt: createdAt,
                modifiedAt: modifiedAt
            )
            defer { try? FileManager.default.removeItem(at: multipartURL) }

            let url = baseURL.appending(path: "api/assets")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(checksumHex, forHTTPHeaderField: "x-immich-checksum")
            credential.apply(to: &request)

            let (data, response) = try await self.uploadSession.upload(for: request, fromFile: multipartURL)
            guard let http = response as? HTTPURLResponse else {
                throw FPAPIError.invalidResponse
            }
            switch http.statusCode {
            case 200...201:
                let decoded = try self.jsonDecoder.decode(UploadAnswer.self, from: data)
                return decoded.id
            case 401, 403:
                throw FPAPIError.notAuthenticated
            default:
                throw FPAPIError.httpError(http.statusCode)
            }
        }
    }

    func fetchAlbumNames() async throws -> [String] {
        try await fetchAlbums().map(\.albumName)
    }

    func createAlbum(name: String, assetIds: [String]) async throws -> String {
        struct CreateAlbumBody: Encodable {
            let albumName: String
            let assetIds: [String]
        }
        struct CreateAlbumResponse: Decodable {
            let id: String
        }
        let bodyData = try jsonEncoder.encode(CreateAlbumBody(albumName: name, assetIds: assetIds))
        return try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/albums")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            credential.apply(to: &request)
            request.httpBody = bodyData

            let (data, _) = try await self.executeDataRequest(request)
            return try self.jsonDecoder.decode(CreateAlbumResponse.self, from: data).id
        }
    }

    func addAssetsToAlbum(albumId: String, assetIds: [String]) async throws {
        guard !assetIds.isEmpty else { return }
        struct AddBody: Encodable {
            let albumIds: [String]
            let assetIds: [String]
        }
        let bodyData = try jsonEncoder.encode(AddBody(albumIds: [albumId], assetIds: assetIds))
        try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/albums/assets")
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            credential.apply(to: &request)
            request.httpBody = bodyData

            _ = try await self.executeDataRequest(request)
        }
    }

    // MARK: - Hilfsfunktionen

    private static func writeMultipartUploadFile(
        sourceURL: URL,
        filename: String,
        boundary: String,
        createdAt: Date,
        modifiedAt: Date
    ) throws -> URL {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fp-upload-\(UUID().uuidString).multipart")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)

        let out = try FileHandle(forWritingTo: tempURL)
        defer { try? out.close() }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let fields: [(String, String)] = [
            ("fileCreatedAt", iso.string(from: createdAt)),
            ("fileModifiedAt", iso.string(from: modifiedAt)),
            ("filename", filename),
        ]

        func writeText(_ text: String) throws {
            try out.write(contentsOf: Data(text.utf8))
        }

        for (name, value) in fields {
            try writeText("--\(boundary)\r\n")
            try writeText("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try writeText("\(value)\r\n")
        }

        try writeText("--\(boundary)\r\n")
        try writeText("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(filename)\"\r\n")
        try writeText("Content-Type: application/octet-stream\r\n\r\n")

        let source = try FileHandle(forReadingFrom: sourceURL)
        defer { try? source.close() }
        while true {
            let chunk = try source.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try out.write(contentsOf: chunk)
        }

        try writeText("\r\n--\(boundary)--\r\n")
        return tempURL
    }

    private func performSearchMetadata(
        filter: FPSearchFilter,
        cursor: String?,
        size: Int
    ) async throws -> (assets: [FPAssetDTO], nextCursor: String?) {
        let clampedSize = min(max(size, 1), 1000)
        let body = FPSearchMetadataBody(
            filter: filter,
            orderBy: FPSearchOrder(field: "fileCreatedAt", direction: "desc"),
            cursor: cursor,
            size: clampedSize,
            withExif: false
        )
        let bodyData = try jsonEncoder.encode(body)

        return try await performWithFailover { baseURL, credential in
            let url = baseURL.appending(path: "api/search/metadata")
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            credential.apply(to: &request)
            request.httpBody = bodyData

            let (data, _) = try await self.executeDataRequest(request)
            let decoded = try self.jsonDecoder.decode(FPSearchResponseDTO.self, from: data)
            let items = decoded.assets.items ?? []
            let next = decoded.assets.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            let filtered = items.filter { $0.isTrashed != true && $0.visibility != "hidden" }
            return (filtered, items.isEmpty ? nil : next)
        }
    }

    static func monthRangeISO(for yearMonth: String) -> (start: String, end: String)? {
        let parts = yearMonth.split(separator: "-")
        guard parts.count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              (1...12).contains(month) else {
            return nil
        }
        let nextYear = month == 12 ? year + 1 : year
        let nextMonth = month == 12 ? 1 : month + 1
        let start = String(format: "%04d-%02d-01T00:00:00.000Z", year, month)
        let end = String(format: "%04d-%02d-01T00:00:00.000Z", nextYear, nextMonth)
        return (start, end)
    }
}
