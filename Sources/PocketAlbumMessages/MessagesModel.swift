import CryptoKit
import Foundation
import ImageIO
import Observation
import os
import Security
import UIKit
import UniformTypeIdentifiers

// MARK: - Host-Brücke

@MainActor
protocol MessagesPickerHost: AnyObject {
    func insertAttachment(at fileURL: URL, alternateFilename: String) async throws
    func requestPresentationStyle(expanded: Bool)
    func openHostApp()
}

// MARK: - Fehler & Sektionen

enum MessagesPickerProblem: LocalizedError, Sendable {
    case missingConfiguration
    case unauthorized
    case noConversation
    case downloadFailed(Int)
    case unsupportedMedia
    case certificateUntrusted

    var errorDescription: String? {
        switch self {
        case .missingConfiguration:
            return String(localized: "Pocket Album ist nicht mit einem Immich-Server verbunden.")
        case .unauthorized:
            return String(localized: "Die Anmeldung ist abgelaufen. Öffne Pocket Album und melde dich erneut an.")
        case .noConversation:
            return String(localized: "In Nachrichten ist aktuell keine Unterhaltung geöffnet.")
        case .downloadFailed(let status):
            return String(localized: "Immich konnte das Medium nicht liefern (HTTP \(status)).")
        case .unsupportedMedia:
            return String(localized: "Das Medium konnte nicht für Nachrichten vorbereitet werden.")
        case .certificateUntrusted:
            return String(localized: "Das Server-Zertifikat wird nicht als vertrauenswürdig eingestuft. Öffne Pocket Album, um dem Zertifikat zu vertrauen.")
        }
    }
}

enum MessagesPickerSection: String, CaseIterable, Identifiable {
    case recents
    case favorites
    case albums

    var id: Self { self }

    var title: String {
        switch self {
        case .recents: return "Zuletzt"
        case .favorites: return "Favoriten"
        case .albums: return "Alben"
        }
    }
}

// MARK: - Schlanke API-Modelle (ohne SwiftData)

struct MessagesAsset: Identifiable, Hashable, Codable, Sendable {
    struct ExifDTO: Hashable, Codable, Sendable {
        let city: String?
        let state: String?
        let country: String?
        let exifImageWidth: Int?
        let exifImageHeight: Int?
    }

    let id: String
    let type: String?
    let originalFileName: String?
    let thumbhash: String?
    let isTrashed: Bool?
    let visibility: String?
    var orientation: Int? = nil
    var fileCreatedAt: String? = nil
    var localDateTime: String? = nil
    var width: Int? = nil
    var height: Int? = nil
    var exifInfo: ExifDTO? = nil

    var isImage: Bool {
        (type ?? "IMAGE").uppercased() == "IMAGE"
    }

    func toBentoInput() -> BentoPhotoInput {
        let ratio = BentoPhotoInput.normalizedAspectRatio(
            width: width ?? exifInfo?.exifImageWidth,
            height: height ?? exifInfo?.exifImageHeight,
            orientation: orientation
        )
        return BentoPhotoInput(
            id: id,
            aspectRatio: ratio,
            city: exifInfo?.city,
            state: exifInfo?.state,
            country: exifInfo?.country,
            localDateTime: localDateTime,
            fileCreatedAt: fileCreatedAt ?? ""
        )
    }
}

struct MessagesCollageSession: Identifiable, Equatable {
    let id = UUID()
    let photos: [BentoPhotoInput]
    let albumTitle: String?
}

struct MessagesAlbum: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let albumName: String
    let assetCount: Int?
    let albumThumbnailAssetId: String?
    let lastModifiedAssetTimestamp: String?
}

// MARK: - REST-Client für iMessage

private actor MessagesImmichClient {
    private struct SearchMetadataBody: Encodable {
        struct Order: Encodable {
            let field: String
            let direction: String
        }
        struct Filter: Encodable {
            struct StringCondition: Encodable {
                var eq: NullableString?
                var `in`: [String]?
                var like: String?
            }
            struct BoolCondition: Encodable {
                let eq: Bool
            }
            struct IdsCondition: Encodable {
                let any: [String]
            }
            enum NullableString: Encodable {
                case null
                case value(String)
                func encode(to encoder: Encoder) throws {
                    var c = encoder.singleValueContainer()
                    switch self {
                    case .null: try c.encodeNil()
                    case .value(let v): try c.encode(v)
                    }
                }
            }

            var type: StringCondition?
            var visibility: StringCondition?
            var isFavorite: BoolCondition?
            var trashedAt: StringCondition?
            var originalFileName: StringCondition?
            var albumIds: IdsCondition?
        }

        let filter: Filter
        let orderBy: Order?
        let cursor: String?
        let size: Int
        let withExif: Bool
    }

    private struct SmartSearchBody: Encodable {
        let query: String
        let filter: SearchMetadataBody.Filter
        let size: Int
    }

    private struct SearchResponseDTO: Decodable {
        struct PageDTO: Decodable {
            let items: [MessagesAsset]?
            let nextCursor: String?
        }
        let assets: PageDTO
    }

    private struct ServerFeaturesDTO: Decodable {
        let smartSearch: Bool?
    }

    let config: FileProviderSharedConfig
    private let trustDelegate: SecureSessionDelegate
    private let session: URLSession
    private let downloadSession: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private var preferredBaseURL: URL?
    private var cachedSmartSearch: Bool?

    init(config: FileProviderSharedConfig) {
        self.config = config
        let delegate = SecureSessionDelegate(pinsByOrigin: config.resolvedTrustedCertificatesByOrigin())
        self.trustDelegate = delegate

        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 64 * 1024 * 1024)
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        let dlCfg = URLSessionConfiguration.default
        dlCfg.urlCache = nil
        dlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        dlCfg.timeoutIntervalForRequest = 30
        dlCfg.timeoutIntervalForResource = 300
        dlCfg.waitsForConnectivity = false
        self.downloadSession = URLSession(configuration: dlCfg, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
        downloadSession.finishTasksAndInvalidate()
    }

    func fetchRecentPhotos(cursor: String?, size: Int = 60) async throws -> (items: [MessagesAsset], nextCursor: String?) {
        let filter = SearchMetadataBody.Filter(
            type: .init(eq: .value("IMAGE")),
            visibility: .init(in: ["timeline"]),
            trashedAt: .init(eq: .null)
        )
        return try await searchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchFavoritePhotos(cursor: String?, size: Int = 60) async throws -> (items: [MessagesAsset], nextCursor: String?) {
        let filter = SearchMetadataBody.Filter(
            type: .init(eq: .value("IMAGE")),
            visibility: .init(in: ["timeline"]),
            isFavorite: .init(eq: true),
            trashedAt: .init(eq: .null)
        )
        return try await searchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchAlbumPhotos(albumId: String, cursor: String?, size: Int = 60) async throws -> (items: [MessagesAsset], nextCursor: String?) {
        let filter = SearchMetadataBody.Filter(
            type: .init(eq: .value("IMAGE")),
            trashedAt: .init(eq: .null),
            albumIds: .init(any: [albumId])
        )
        return try await searchMetadata(filter: filter, cursor: cursor, size: size)
    }

    func fetchAlbums() async throws -> [MessagesAlbum] {
        try await performWithFailover { baseURL in
            async let own = self.fetchAlbumsRequest(baseURL: baseURL, sharedOnly: false)
            async let shared = self.fetchAlbumsRequest(baseURL: baseURL, sharedOnly: true)

            let ownList = try await own
            let sharedList = (try? await shared) ?? []

            var byId: [String: MessagesAlbum] = [:]
            for album in ownList + sharedList where (album.assetCount ?? 0) > 0 {
                byId[album.id] = album
            }
            return byId.values.sorted {
                ($0.lastModifiedAssetTimestamp ?? "") > ($1.lastModifiedAssetTimestamp ?? "")
            }
        }
    }

    func searchPhotos(query: String) async throws -> [MessagesAsset] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if cachedSmartSearch == nil {
            cachedSmartSearch = await fetchSupportsSmartSearch()
        }

        let baseFilter = SearchMetadataBody.Filter(
            type: .init(eq: .value("IMAGE")),
            visibility: .init(in: ["timeline"]),
            trashedAt: .init(eq: .null)
        )

        if cachedSmartSearch == true {
            let bodyData = try encoder.encode(SmartSearchBody(query: trimmed, filter: baseFilter, size: 100))
            do {
                return try await performWithFailover { baseURL in
                    var request = URLRequest(url: baseURL.appending(path: "api/search/smart"), cachePolicy: .reloadIgnoringLocalCacheData)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    self.applyAuth(to: &request)
                    request.httpBody = bodyData

                    let (data, _) = try await self.execute(request)
                    let decoded = try self.decoder.decode(SearchResponseDTO.self, from: data)
                    return Self.filterVisiblePhotos(decoded.assets.items ?? [])
                }
            } catch {
                if Self.isAuthOrCertError(error) { throw error }
            }
        }

        var fallbackFilter = baseFilter
        fallbackFilter.originalFileName = .init(like: trimmed)
        let result = try await searchMetadata(filter: fallbackFilter, cursor: nil, size: 100)
        return result.items
    }

    func fetchThumbnailData(assetId: String, size: String = "thumbnail") async throws -> Data {
        try await performWithFailover { baseURL in
            guard var components = URLComponents(
                url: baseURL.appending(path: "api/assets/\(assetId)/thumbnail"),
                resolvingAgainstBaseURL: false
            ) else {
                throw MessagesPickerProblem.missingConfiguration
            }
            components.queryItems = [URLQueryItem(name: "size", value: size)]
            guard let url = components.url else { throw MessagesPickerProblem.missingConfiguration }
            var request = URLRequest(url: url)
            self.applyAuth(to: &request)
            let (data, _) = try await self.execute(request)
            return data
        }
    }

    func downloadMediaToTempFile(asset: MessagesAsset, original: Bool) async throws -> (url: URL, filename: String) {
        let shouldFetchOriginal = original || !asset.isImage
        let serverFilename = await fetchOriginalFilename(assetId: asset.id) ?? asset.originalFileName ?? asset.id
        let folder = try MessagesTempFiles.makeTransferDirectory()

        if shouldFetchOriginal {
            let tempFile = try await performWithFailover { baseURL in
                let url = baseURL.appending(path: "api/assets/\(asset.id)/original")
                var request = URLRequest(url: url)
                self.applyAuth(to: &request)
                let (downloaded, response) = try await self.downloadSession.download(for: request)
                guard let http = response as? HTTPURLResponse else {
                    try? FileManager.default.removeItem(at: downloaded)
                    throw MessagesPickerProblem.downloadFailed(-1)
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    try? FileManager.default.removeItem(at: downloaded)
                    throw MessagesPickerProblem.unauthorized
                }
                guard (200...299).contains(http.statusCode) else {
                    try? FileManager.default.removeItem(at: downloaded)
                    throw MessagesPickerProblem.downloadFailed(http.statusCode)
                }
                return downloaded
            }
            let safeName = MessagesTempFiles.safeFilename(serverFilename, fallback: asset.id)
            let target = folder.appendingPathComponent(safeName, isDirectory: false)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: tempFile, to: target)
            return (target, safeName)
        }

        let previewData = try await fetchThumbnailData(assetId: asset.id, size: "preview")
        let rawTarget = folder.appendingPathComponent("preview-raw", isDirectory: false)
        try previewData.write(to: rawTarget, options: .atomic)
        return try MessagesTempFiles.prepareImageForMessages(
            sourceFile: rawTarget,
            in: folder,
            suggestedName: serverFilename,
            fallback: asset.id
        )
    }

    // MARK: - Interne Helfer

    private func fetchOriginalFilename(assetId: String) async -> String? {
        struct AssetNameDTO: Decodable { let originalFileName: String? }
        return try? await performWithFailover { baseURL in
            var request = URLRequest(url: baseURL.appending(path: "api/assets/\(assetId)"))
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            self.applyAuth(to: &request)
            let (data, _) = try await self.execute(request)
            return try self.decoder.decode(AssetNameDTO.self, from: data).originalFileName
        }
    }

    private func fetchSupportsSmartSearch() async -> Bool {
        (try? await performWithFailover { baseURL in
            var request = URLRequest(url: baseURL.appending(path: "api/server/features"))
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            self.applyAuth(to: &request)
            let (data, _) = try await self.execute(request)
            return try self.decoder.decode(ServerFeaturesDTO.self, from: data).smartSearch ?? false
        }) ?? false
    }

    private func fetchAlbumsRequest(baseURL: URL, sharedOnly: Bool) async throws -> [MessagesAlbum] {
        var url = baseURL.appending(path: "api/albums")
        if sharedOnly, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "isShared", value: "true")]
            if let built = components.url { url = built }
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuth(to: &request)
        let (data, _) = try await execute(request)
        return try decoder.decode([MessagesAlbum].self, from: data)
    }

    private func searchMetadata(
        filter: SearchMetadataBody.Filter,
        cursor: String?,
        size: Int
    ) async throws -> (items: [MessagesAsset], nextCursor: String?) {
        let body = SearchMetadataBody(
            filter: filter,
            orderBy: .init(field: "fileCreatedAt", direction: "desc"),
            cursor: cursor,
            size: min(max(size, 1), 250),
            withExif: true
        )
        let bodyData = try encoder.encode(body)

        return try await performWithFailover { baseURL in
            var request = URLRequest(
                url: baseURL.appending(path: "api/search/metadata"),
                cachePolicy: .reloadIgnoringLocalCacheData
            )
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            self.applyAuth(to: &request)
            request.httpBody = bodyData

            let (data, _) = try await self.execute(request)
            let decoded = try self.decoder.decode(SearchResponseDTO.self, from: data)
            let filtered = Self.filterVisiblePhotos(decoded.assets.items ?? [])
            let next = decoded.assets.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            return (filtered, (decoded.assets.items ?? []).isEmpty ? nil : next)
        }
    }

    nonisolated private func applyAuth(to request: inout URLRequest) {
        if !config.apiKey.isEmpty {
            request.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        } else if let sessionToken = config.sessionToken, !sessionToken.isEmpty {
            request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        }
    }

    private func performWithFailover<T: Sendable>(
        _ operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        var candidates = config.candidateBaseURLs
        guard !candidates.isEmpty else {
            throw MessagesPickerProblem.missingConfiguration
        }
        if let preferredBaseURL, let idx = candidates.firstIndex(of: preferredBaseURL), idx > 0 {
            candidates.remove(at: idx)
            candidates.insert(preferredBaseURL, at: 0)
        }

        var lastError: Error = MessagesPickerProblem.missingConfiguration
        for baseURL in candidates {
            try Task.checkCancellation()
            do {
                let result = try await operation(baseURL)
                preferredBaseURL = baseURL
                return result
            } catch let error as URLError where error.code != .cancelled {
                if Self.isCertificateError(error) {
                    throw MessagesPickerProblem.certificateUntrusted
                }
                lastError = error
                continue
            } catch {
                throw error
            }
        }
        throw lastError
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MessagesPickerProblem.downloadFailed(-1)
        }
        switch http.statusCode {
        case 200...299:
            return (data, http)
        case 401, 403:
            throw MessagesPickerProblem.unauthorized
        default:
            throw MessagesPickerProblem.downloadFailed(http.statusCode)
        }
    }

    private static func filterVisiblePhotos(_ items: [MessagesAsset]) -> [MessagesAsset] {
        items.filter { $0.isImage && $0.isTrashed != true && $0.visibility != "locked" && $0.visibility != "hidden" }
    }

    private static func isCertificateError(_ error: URLError) -> Bool {
        if error.failureURLPeerTrust != nil { return true }
        let code = (error as NSError).code
        return [
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid,
            NSURLErrorClientCertificateRejected,
            NSURLErrorClientCertificateRequired,
        ].contains(code)
    }

    private static func isAuthOrCertError(_ error: Error) -> Bool {
        if case MessagesPickerProblem.unauthorized = error { return true }
        if case MessagesPickerProblem.certificateUntrusted = error { return true }
        return false
    }
}

// MARK: - Temp-Dateien

private enum MessagesTempFiles {
    private static let folderPrefix = "Sending-"

    static func makeTransferDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func safeFilename(_ raw: String, fallback: String) -> String {
        let last = URL(fileURLWithPath: raw).lastPathComponent
        if last.isEmpty || last == "." || last == ".." || last == "/" {
            return fallback
        }
        return last
    }

    static func prepareImageForMessages(
        sourceFile: URL,
        in folder: URL,
        suggestedName: String,
        fallback: String
    ) throws -> (url: URL, filename: String) {
        let stem = (safeFilename(suggestedName, fallback: fallback) as NSString).deletingPathExtension
        let safeStem = stem.isEmpty ? fallback : stem

        guard let source = CGImageSourceCreateWithURL(sourceFile as CFURL, nil),
              let typeID = CGImageSourceGetType(source) as String?,
              let utType = UTType(typeID) else {
            throw MessagesPickerProblem.unsupportedMedia
        }

        if let kept = [UTType.jpeg, .heic, .png].first(where: { utType.conforms(to: $0) }) {
            let ext = kept.preferredFilenameExtension ?? "jpg"
            let filename = "\(safeStem).\(ext)"
            let target = folder.appendingPathComponent(filename, isDirectory: false)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: sourceFile, to: target)
            return (target, filename)
        }

        let filename = "\(safeStem).jpg"
        let target = folder.appendingPathComponent(filename, isDirectory: false)
        guard let dest = CGImageDestinationCreateWithURL(
            target as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw MessagesPickerProblem.unsupportedMedia
        }
        CGImageDestinationAddImageFromSource(
            dest,
            source,
            0,
            [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        )
        guard CGImageDestinationFinalize(dest) else {
            throw MessagesPickerProblem.unsupportedMedia
        }
        try? FileManager.default.removeItem(at: sourceFile)
        return (target, filename)
    }

    static func sweepExpiredTransfers() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-86_400)
        let entries = (try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.creationDateKey]
        )) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(folderPrefix) {
            let created = (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            if let created, created < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }
}

// MARK: - Feed & Library-Modell

@MainActor
@Observable
final class MessagesPhotoFeed {
    enum Source: Equatable {
        case recents
        case favorites
        case album(String)
        case search(String)
    }

    private(set) var photos: [MessagesAsset] = []
    private(set) var isLoading = false
    private(set) var reachedEnd = false
    private(set) var problem: String?
    @ObservationIgnored var onUnauthorized: (() -> Void)?

    private let client: MessagesImmichClient
    let source: Source
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var seenIds: Set<String> = []

    fileprivate init(client: MessagesImmichClient, source: Source) {
        self.client = client
        self.source = source
    }

    func loadMore() async {
        guard !isLoading, !reachedEnd else { return }
        isLoading = true
        defer { isLoading = false }
        problem = nil

        do {
            switch source {
            case .recents:
                let page = try await client.fetchRecentPhotos(cursor: nextCursor)
                append(page.items)
                nextCursor = page.nextCursor
                reachedEnd = (page.nextCursor == nil)
            case .favorites:
                let page = try await client.fetchFavoritePhotos(cursor: nextCursor)
                append(page.items)
                nextCursor = page.nextCursor
                reachedEnd = (page.nextCursor == nil)
            case .album(let albumId):
                let page = try await client.fetchAlbumPhotos(albumId: albumId, cursor: nextCursor)
                append(page.items)
                nextCursor = page.nextCursor
                reachedEnd = (page.nextCursor == nil)
            case .search(let query):
                let items = try await client.searchPhotos(query: query)
                append(items)
                reachedEnd = true
            }
        } catch {
            if error.isCancellationError { return }
            if case MessagesPickerProblem.unauthorized = error {
                onUnauthorized?()
                return
            }
            problem = error.localizedDescription
        }
    }

    func reload() async {
        photos = []
        nextCursor = nil
        seenIds.removeAll()
        reachedEnd = false
        problem = nil
        await loadMore()
    }

    private func append(_ newItems: [MessagesAsset]) {
        let fresh = newItems.filter { seenIds.insert($0.id).inserted }
        photos.append(contentsOf: fresh)
    }
}

@MainActor
@Observable
final class MessagesLibrary {
    private let client: MessagesImmichClient
    let thumbnails: MessagesThumbnailLoader
    let recents: MessagesPhotoFeed
    let favorites: MessagesPhotoFeed
    private(set) var albums: [MessagesAlbum]?
    private(set) var albumsProblem: String?
    private(set) var searchFeed: MessagesPhotoFeed?
    let accountFingerprint: String

    @ObservationIgnored var onUnauthorized: (() -> Void)?

    init(config: FileProviderSharedConfig) {
        let client = MessagesImmichClient(config: config)
        self.client = client
        self.thumbnails = MessagesThumbnailLoader { assetId in
            try await client.fetchThumbnailData(assetId: assetId, size: "thumbnail")
        }
        let pinsSummary = config.resolvedTrustedCertificatesByOrigin()
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        self.accountFingerprint = "\(config.serverURL)|\(config.activeServerURL ?? "")|\(config.apiKey)|\(config.sessionToken ?? "")|\(pinsSummary)"
        self.recents = MessagesPhotoFeed(client: client, source: .recents)
        self.favorites = MessagesPhotoFeed(client: client, source: .favorites)
        self.recents.onUnauthorized = { [weak self] in self?.onUnauthorized?() }
        self.favorites.onUnauthorized = { [weak self] in self?.onUnauthorized?() }
    }

    func loadAlbums() async {
        guard albums == nil else { return }
        albumsProblem = nil
        do {
            albums = try await client.fetchAlbums()
        } catch {
            if error.isCancellationError { return }
            if case MessagesPickerProblem.unauthorized = error {
                onUnauthorized?()
                return
            }
            albumsProblem = error.localizedDescription
        }
    }

    func feed(for album: MessagesAlbum) -> MessagesPhotoFeed {
        let feed = MessagesPhotoFeed(client: client, source: .album(album.id))
        feed.onUnauthorized = { [weak self] in self?.onUnauthorized?() }
        return feed
    }

    func startSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchFeed = nil
            return
        }
        let feed = MessagesPhotoFeed(client: client, source: .search(trimmed))
        feed.onUnauthorized = { [weak self] in self?.onUnauthorized?() }
        searchFeed = feed
    }

    func clearSearch() {
        searchFeed = nil
    }

    func downloadMedia(asset: MessagesAsset, original: Bool) async throws -> (url: URL, filename: String) {
        try await client.downloadMediaToTempFile(asset: asset, original: original)
    }

    func fetchPreviewCGImage(assetId: String, maxPixelSize: Int = 1024) async -> CGImage? {
        guard let data = try? await client.fetchThumbnailData(assetId: assetId, size: "preview") else {
            return nil
        }
        return BentoCollageRenderer.decodeOrientedCGImage(from: data, maxPixelSize: maxPixelSize)
    }
}

// MARK: - Haupt-ViewModel für iMessage

@MainActor
@Observable
final class MessagesModel {
    enum Phase {
        case loading
        case unconfigured(sessionEnded: Bool)
        case ready(MessagesLibrary)
    }

    static let appGroupIdentifier = "group.com.ralksta.pocketalbum"
    private static let originalsDefaultsKey = "messages.sendsOriginals"
    private static let groupDefaults = UserDefaults(suiteName: appGroupIdentifier)

    private(set) var phase: Phase = .loading
    var isExpanded = false
    var section: MessagesPickerSection = .recents
    var sendsOriginals: Bool = groupDefaults?.bool(forKey: originalsDefaultsKey) ?? false {
        didSet {
            Self.groupDefaults?.set(sendsOriginals, forKey: Self.originalsDefaultsKey)
        }
    }
    var searchRequested = false
    private(set) var sendingAssetIds: Set<String> = []
    private(set) var inFieldAssetId: String?
    var problem: String?

    // MARK: Bento-Collage-Modus
    var isCollageMode = false
    private(set) var collageSelectedIds: [String] = []
    private var collageAssetsById: [String: MessagesAsset] = [:]
    var activeCollageSession: MessagesCollageSession?

    @ObservationIgnored weak var host: (any MessagesPickerHost)?
    @ObservationIgnored private var lastInsertTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.ralksta.pocketalbum", category: "MessagesModel")

    static func loadSharedConfig() -> FileProviderSharedConfig? {
        if let container = FileProviderSharedConfigStore.containerURL(),
           let config = FileProviderSharedConfigStore.load(from: container) {
            return config
        }
        if let fallbackContainer = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return FileProviderSharedConfigStore.load(from: fallbackContainer)
        }
        return nil
    }

    func becameActive() {
        MessagesTempFiles.sweepExpiredTransfers()

        guard let config = Self.loadSharedConfig(),
              (!config.apiKey.isEmpty || !(config.sessionToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
              !config.candidateBaseURLs.isEmpty else {
            phase = .unconfigured(sessionEnded: false)
            inFieldAssetId = nil
            return
        }

        let pinsSummary = config.resolvedTrustedCertificatesByOrigin()
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        let newFingerprint = "\(config.serverURL)|\(config.activeServerURL ?? "")|\(config.apiKey)|\(config.sessionToken ?? "")|\(pinsSummary)"
        if case .ready(let existing) = phase, existing.accountFingerprint == newFingerprint {
            return
        }

        let library = MessagesLibrary(config: config)
        library.onUnauthorized = { [weak self] in
            self?.phase = .unconfigured(sessionEnded: true)
        }
        phase = .ready(library)
        inFieldAssetId = nil
    }

    func expand(searching: Bool) {
        searchRequested = searching
        host?.requestPresentationStyle(expanded: true)
    }

    func openHostApp() {
        host?.openHostApp()
    }

    func toggleCollageMode() {
        isCollageMode.toggle()
        if !isCollageMode {
            collageSelectedIds.removeAll()
        }
    }

    func collageNumber(for assetId: String) -> Int? {
        collageSelectedIds.firstIndex(of: assetId).map { $0 + 1 }
    }

    func toggleCollageSelection(_ asset: MessagesAsset) {
        guard asset.isImage else { return }
        if let idx = collageSelectedIds.firstIndex(of: asset.id) {
            collageSelectedIds.remove(at: idx)
        } else if collageSelectedIds.count < BentoCollageLimits.maxPhotos {
            collageSelectedIds.append(asset.id)
            collageAssetsById[asset.id] = asset
        }
    }

    func openCollageEditor(albumTitle: String?) {
        let inputs = collageSelectedIds.compactMap { collageAssetsById[$0]?.toBentoInput() }
        guard inputs.count >= BentoCollageLimits.minPhotos else { return }
        activeCollageSession = MessagesCollageSession(photos: inputs, albumTitle: albumTitle)
        host?.requestPresentationStyle(expanded: true)
    }

    func closeCollageEditor() {
        activeCollageSession = nil
    }

    func insertCollageFile(at url: URL, filename: String) async throws {
        guard let host else {
            throw MessagesPickerProblem.noConversation
        }
        try await host.insertAttachment(at: url, alternateFilename: filename)
        activeCollageSession = nil
        isCollageMode = false
        collageSelectedIds.removeAll()
        if isExpanded {
            host.requestPresentationStyle(expanded: false)
        }
    }

    func send(_ asset: MessagesAsset, original: Bool) {
        guard !sendingAssetIds.contains(asset.id),
              case .ready(let library) = phase,
              let host else { return }

        sendingAssetIds.insert(asset.id)
        let fetch = Task { try await library.downloadMedia(asset: asset, original: original) }
        let previous = lastInsertTask
        lastInsertTask = Task { @MainActor in
            defer { sendingAssetIds.remove(asset.id) }
            do {
                let file = try await fetch.value
                await previous?.value
                try await host.insertAttachment(at: file.url, alternateFilename: file.filename)
                inFieldAssetId = asset.id
                logger.info("Medium für Nachrichten eingefügt (original: \(original, privacy: .public)).")
                if isExpanded {
                    host.requestPresentationStyle(expanded: false)
                }
            } catch {
                await previous?.value
                handleFailure(error, library: library)
            }
        }
    }

    private func handleFailure(_ error: Error, library: MessagesLibrary) {
        if error.isCancellationError { return }
        if case MessagesPickerProblem.unauthorized = error {
            library.onUnauthorized?()
            return
        }
        logger.error("Einfügen in Nachrichten fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        problem = error.localizedDescription
    }
}

private extension Error {
    var isCancellationError: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
