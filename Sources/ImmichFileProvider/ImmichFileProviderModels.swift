import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers
import os

/// Transport-Wrapper für nicht-`Sendable` Objective-C-Callback-Objekte der FileProvider-API.
struct FPUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

// MARK: - Item-Identifier-Schema

/// Deterministische `NSFileProviderItemIdentifier`-Abbildung für Immich-Ordner und -Assets.
enum ImmichFPIdentifier: Equatable, Sendable {
    case root
    case recent
    case favorites
    case albums
    case people
    case years
    case upload
    case uploadFolder(relativePath: String)
    case uploadReceipt(parentRawValue: String, receiptId: String)
    case album(id: String)
    case person(id: String)
    case year(String)
    case month(String)
    case asset(parentRawValue: String, assetId: String)

    static let recentRaw = "folder:recent:v3"
    static let favoritesRaw = "folder:favorites:v3"
    static let albumsRaw = "folder:albums:v3"
    static let peopleRaw = "folder:people:v3"
    static let yearsRaw = "folder:years:v3"
    static let uploadRaw = "folder:upload:v4"

    private static let albumPrefix = "folder:album:"
    private static let personPrefix = "folder:person:"
    private static let yearPrefix = "folder:year:"
    private static let monthPrefix = "folder:month:"
    private static let uploadFolderPrefix = "upload-folder|"
    private static let uploadReceiptPrefix = "upload-receipt|"
    private static let assetPrefix = "asset|"

    init?(rawValue: String) {
        if rawValue == NSFileProviderItemIdentifier.rootContainer.rawValue {
            self = .root
            return
        }
        switch rawValue {
        case Self.recentRaw:
            self = .recent
        case Self.favoritesRaw:
            self = .favorites
        case Self.albumsRaw:
            self = .albums
        case Self.peopleRaw:
            self = .people
        case Self.yearsRaw:
            self = .years
        case Self.uploadRaw:
            self = .upload
        default:
            if rawValue.hasPrefix(Self.albumPrefix) {
                let id = String(rawValue.dropFirst(Self.albumPrefix.count))
                guard !id.isEmpty else { return nil }
                self = .album(id: id)
            } else if rawValue.hasPrefix(Self.personPrefix) {
                let id = String(rawValue.dropFirst(Self.personPrefix.count))
                guard !id.isEmpty else { return nil }
                self = .person(id: id)
            } else if rawValue.hasPrefix(Self.yearPrefix) {
                let year = String(rawValue.dropFirst(Self.yearPrefix.count))
                guard year.count == 4, year.allSatisfy(\.isNumber) else { return nil }
                self = .year(year)
            } else if rawValue.hasPrefix(Self.monthPrefix) {
                let month = String(rawValue.dropFirst(Self.monthPrefix.count))
                guard month.count == 7, month.dropFirst(4).first == "-" else { return nil }
                self = .month(month)
            } else if rawValue.hasPrefix(Self.uploadFolderPrefix) {
                let relativePath = String(rawValue.dropFirst(Self.uploadFolderPrefix.count))
                guard Self.isValidUploadRelativePath(relativePath) else { return nil }
                self = .uploadFolder(relativePath: relativePath)
            } else if rawValue.hasPrefix(Self.uploadReceiptPrefix) {
                let remainder = rawValue.dropFirst(Self.uploadReceiptPrefix.count)
                guard let separator = remainder.lastIndex(of: "|") else { return nil }
                let parentRaw = String(remainder[..<separator])
                let receiptId = String(remainder[remainder.index(after: separator)...])
                guard !parentRaw.isEmpty, !parentRaw.hasPrefix("|"),
                      !receiptId.isEmpty, !receiptId.contains("|") else { return nil }
                self = .uploadReceipt(parentRawValue: parentRaw, receiptId: receiptId)
            } else if rawValue.hasPrefix(Self.assetPrefix) {
                let remainder = rawValue.dropFirst(Self.assetPrefix.count)
                guard let separator = remainder.lastIndex(of: "|") else { return nil }
                let parentRaw = String(remainder[..<separator])
                let assetId = String(remainder[remainder.index(after: separator)...])
                guard !parentRaw.isEmpty, !parentRaw.hasPrefix("|"),
                      !assetId.isEmpty, !assetId.contains("|") else { return nil }
                self = .asset(parentRawValue: parentRaw, assetId: assetId)
            } else {
                return nil
            }
        }
    }

    init?(itemIdentifier: NSFileProviderItemIdentifier) {
        self.init(rawValue: itemIdentifier.rawValue)
    }

    var rawValue: String {
        switch self {
        case .root:
            return NSFileProviderItemIdentifier.rootContainer.rawValue
        case .recent:
            return Self.recentRaw
        case .favorites:
            return Self.favoritesRaw
        case .albums:
            return Self.albumsRaw
        case .people:
            return Self.peopleRaw
        case .years:
            return Self.yearsRaw
        case .upload:
            return Self.uploadRaw
        case .uploadFolder(let relativePath):
            return "\(Self.uploadFolderPrefix)\(relativePath)"
        case .uploadReceipt(let parentRawValue, let receiptId):
            return "\(Self.uploadReceiptPrefix)\(parentRawValue)|\(receiptId)"
        case .album(let id):
            return "\(Self.albumPrefix)\(id)"
        case .person(let id):
            return "\(Self.personPrefix)\(id)"
        case .year(let year):
            return "\(Self.yearPrefix)\(year)"
        case .month(let yearMonth):
            return "\(Self.monthPrefix)\(yearMonth)"
        case .asset(let parentRawValue, let assetId):
            return "\(Self.assetPrefix)\(parentRawValue)|\(assetId)"
        }
    }

    var fileProviderIdentifier: NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(rawValue)
    }

    var isUploadContainer: Bool {
        switch self {
        case .upload, .uploadFolder:
            return true
        default:
            return false
        }
    }

    var hasWebLink: Bool {
        switch self {
        case .asset(let parentRaw, _):
            if let parent = ImmichFPIdentifier(rawValue: parentRaw), parent.isUploadContainer {
                return false
            }
            return true
        case .album, .person:
            return true
        case .root, .recent, .favorites, .albums, .people, .years, .year, .month,
             .upload, .uploadFolder, .uploadReceipt:
            return false
        }
    }

    var immichWebPath: String? {
        guard hasWebLink else { return nil }
        switch self {
        case .asset(_, let assetId):
            return "/photos/\(assetId)"
        case .album(let albumId):
            return "/albums/\(albumId)"
        case .person(let personId):
            return "/people/\(personId)"
        default:
            return nil
        }
    }

    func webURL(baseURL: URL) -> URL? {
        guard let webPath = immichWebPath else { return nil }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        if basePath.hasSuffix("/api") {
            basePath.removeLast(4)
        }
        components.path = basePath + webPath
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func webURL(for rawIdentifier: String, config: FileProviderSharedConfig?) -> URL? {
        guard let config,
              config.webLinksEnabled != false,
              let parsed = ImmichFPIdentifier(rawValue: rawIdentifier),
              let baseURL = config.candidateBaseURLs.first else {
            return nil
        }
        return parsed.webURL(baseURL: baseURL)
    }

    var appDeepLinkURL: URL? {
        switch self {
        case .asset(_, let assetId), .uploadReceipt(_, let assetId):
            return URL(string: "immichmac://photos/\(assetId)")
        case .album(let albumId):
            return URL(string: "immichmac://albums/\(albumId)")
        case .person(let personId):
            return URL(string: "immichmac://people/\(personId)")
        case .root, .recent, .favorites, .albums, .people, .years, .year, .month,
             .upload, .uploadFolder:
            return nil
        }
    }

    static func appDeepLinkURL(for rawIdentifier: String) -> URL? {
        ImmichFPIdentifier(rawValue: rawIdentifier)?.appDeepLinkURL
    }

    /// Alle statischen Ordner auf der obersten Ebene unter Root.
    static let topLevelContainers: [ImmichFPIdentifier] = [
        .recent,
        .favorites,
        .albums,
        .people,
        .years,
    ]

    static func topLevelContainers(uploadEnabled: Bool) -> [ImmichFPIdentifier] {
        uploadEnabled ? topLevelContainers + [.upload] : topLevelContainers
    }

    private static func isValidUploadRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("\0") else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.isEmpty && segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

// MARK: - API-DTOs (schlank, ohne SwiftData/AppKit)

struct FPAssetDTO: Decodable, Sendable {
    struct ExifDTO: Decodable, Sendable {
        let fileSizeInByte: Int64?
    }

    let id: String
    let type: String
    let originalFileName: String
    let fileCreatedAt: String
    let fileModifiedAt: String
    let isEdited: Bool?
    let isTrashed: Bool?
    let visibility: String?
    let exifInfo: ExifDTO?

    var isVideo: Bool { type.uppercased() == "VIDEO" }
}

struct FPAlbumDTO: Decodable, Sendable {
    let id: String
    let albumName: String
    let createdAt: String?
    let updatedAt: String?
    let assetCount: Int?
}

struct FPAlbumDetailDTO: Decodable, Sendable {
    let id: String
    let albumName: String
    let assetCount: Int?
    let assets: [FPAssetDTO]
}

struct FPPersonDTO: Decodable, Sendable {
    let id: String
    let name: String
    let assetCount: Int?
    let isFavorite: Bool?
    let isHidden: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, assetCount, isFavorite, isHidden
    }

    init(
        id: String,
        name: String,
        assetCount: Int? = nil,
        isFavorite: Bool? = nil,
        isHidden: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.assetCount = assetCount
        self.isFavorite = isFavorite
        self.isHidden = isHidden
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        assetCount = try c.decodeIfPresent(Int.self, forKey: .assetCount)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite)
        isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden)
    }
}

struct FPPeopleResponseDTO: Decodable, Sendable {
    let people: [FPPersonDTO]
    let hasNextPage: Bool?
}

struct FPTimelineBucketDTO: Decodable, Sendable {
    let timeBucket: String
    let count: Int
}

// MARK: - Metadaten & NSFileProviderItem

struct ImmichProviderMetadata: Codable, Sendable, Equatable {
    let identifier: String
    let parentIdentifier: String
    let assetId: String?
    let filename: String
    let isFolder: Bool
    let isVideo: Bool
    let fileSize: Int64?
    let creationDate: Date?
    let modificationDate: Date?
    let childCount: Int?
    let versionTag: String

    /// Fallback-Größe für dataless Placeholders, falls Immich `exifInfo.fileSizeInByte`
    /// nicht mitliefert — verhindert 0-Byte-Anzeigen vor der Materialisierung.
    static let fallbackEstimatedFileSize: Int64 = 4_000_000
}

final class ImmichFileProviderItem: NSObject, NSFileProviderItem {
    let metadata: ImmichProviderMetadata
    private let webLinksEnabled: Bool

    init(metadata: ImmichProviderMetadata, webLinksEnabled: Bool = true) {
        self.metadata = metadata
        self.webLinksEnabled = webLinksEnabled
        super.init()
    }

    var itemIdentifier: NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(metadata.identifier)
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(metadata.parentIdentifier)
    }

    var filename: String {
        metadata.filename
    }

    var contentType: UTType {
        if metadata.isFolder {
            return .folder
        }
        let ext = (metadata.filename as NSString).pathExtension
        if !ext.isEmpty,
           let utType = UTType(filenameExtension: ext),
           utType.conforms(to: .data) {
            return utType
        }
        return metadata.isVideo ? .movie : .jpeg
    }

    var capabilities: NSFileProviderItemCapabilities {
        guard metadata.isFolder else {
            return [.allowsReading]
        }
        switch ImmichFPIdentifier(rawValue: metadata.identifier) {
        case .upload:
            return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems]
        case .uploadFolder:
            return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsDeleting]
        default:
            return [.allowsReading, .allowsContentEnumerating]
        }
    }

    var fileSystemFlags: NSFileProviderFileSystemFlags {
        guard metadata.isFolder else {
            return [.userReadable]
        }
        if let parsed = ImmichFPIdentifier(rawValue: metadata.identifier), parsed.isUploadContainer {
            return [.userReadable, .userWritable, .userExecutable]
        }
        return [.userReadable, .userExecutable]
    }

    #if os(macOS)
    var contentPolicy: NSFileProviderContentPolicy { .downloadLazily }
    #else
    var contentPolicy: NSFileProviderContentPolicy { .downloadLazilyAndEvictOnRemoteUpdate }
    #endif

    var showsWebLink: Bool {
        guard webLinksEnabled else { return false }
        return ImmichFPIdentifier(rawValue: metadata.identifier)?.hasWebLink ?? false
    }

    var userInfo: [AnyHashable: Any]? {
        ["hasWebLink": showsWebLink]
    }

    var documentSize: NSNumber? {
        guard !metadata.isFolder else { return nil }
        let bytes = max(metadata.fileSize ?? ImmichProviderMetadata.fallbackEstimatedFileSize, 1)
        return NSNumber(value: bytes)
    }

    var childItemCount: NSNumber? {
        guard metadata.isFolder, let count = metadata.childCount else { return nil }
        return NSNumber(value: count)
    }

    var creationDate: Date? {
        metadata.creationDate
    }

    var contentModificationDate: Date? {
        metadata.modificationDate ?? metadata.creationDate
    }

    var isUploaded: Bool { true }
    var isUploading: Bool { false }

    var itemVersion: NSFileProviderItemVersion {
        let contentData = Self.boundedUTF8Data(metadata.versionTag, maxBytes: 120, fallback: "1")
        let linkMarker = showsWebLink ? "|weblink" : "|no-weblink"
        let metaData = Self.boundedVersionWithSuffix(
            baseTag: metadata.versionTag,
            suffix: "|v4\(linkMarker)",
            maxBytes: 120
        )
        return NSFileProviderItemVersion(contentVersion: contentData, metadataVersion: metaData)
    }

    private static func boundedUTF8Data(_ string: String, maxBytes: Int, fallback: String) -> Data {
        let utf8 = Data(string.utf8)
        if utf8.isEmpty {
            return Data(fallback.utf8)
        }
        if utf8.count <= maxBytes {
            return utf8
        }
        let digest = SHA256.hash(data: utf8)
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return Data(hex.utf8)
    }

    private static func boundedVersionWithSuffix(baseTag: String, suffix: String, maxBytes: Int) -> Data {
        let combined = "\(baseTag)\(suffix)"
        let combinedData = Data(combined.utf8)
        if combinedData.count <= maxBytes {
            return combinedData
        }
        let digest = SHA256.hash(data: Data(baseTag.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return Data("\(hex)\(suffix)".utf8)
    }
}

// MARK: - Fabrik & Kollisionsauflösung

enum ImmichProviderItemBuilder {
    private static let isoStyleFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoStyleBasic = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private static let monthDisplayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "MMMM"
        return f
    }()

    private static let monthParseFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM"
        return f
    }()

    private static let dayDisplayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func parseISO8601(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        return (try? isoStyleFractional.parse(value)) ?? (try? isoStyleBasic.parse(value))
    }

    static func staticMetadata(for identifier: ImmichFPIdentifier, uploadEnabled: Bool = false) -> ImmichProviderMetadata? {
        let rootId = NSFileProviderItemIdentifier.rootContainer.rawValue
        switch identifier {
        case .root:
            return ImmichProviderMetadata(
                identifier: rootId,
                parentIdentifier: rootId,
                assetId: nil,
                filename: "Immich",
                isFolder: true,
                isVideo: false,
                fileSize: nil,
                creationDate: nil,
                modificationDate: nil,
                childCount: ImmichFPIdentifier.topLevelContainers(uploadEnabled: uploadEnabled).count,
                versionTag: "root-v4-\(uploadEnabled ? 1 : 0)"
            )
        case .recent:
            return folderMetadata(id: identifier.rawValue, parent: rootId, name: "Letzte Fotos", childCount: nil)
        case .favorites:
            return folderMetadata(id: identifier.rawValue, parent: rootId, name: "Favoriten", childCount: nil)
        case .albums:
            return folderMetadata(id: identifier.rawValue, parent: rootId, name: "Alben", childCount: nil)
        case .people:
            return folderMetadata(id: identifier.rawValue, parent: rootId, name: "Personen", childCount: nil)
        case .years:
            return folderMetadata(id: identifier.rawValue, parent: rootId, name: "Jahre", childCount: nil)
        case .upload:
            return folderMetadata(id: identifier.rawValue, parent: rootId, name: "Upload", childCount: nil)
        default:
            return nil
        }
    }

    static func uploadFolderMetadata(
        relativePath: String,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        childCount: Int? = nil
    ) -> ImmichProviderMetadata {
        let components = relativePath.split(separator: "/").map(String.init)
        let name = components.last ?? relativePath
        let parentIdentifier: String
        if components.count > 1 {
            let parentPath = components.dropLast().joined(separator: "/")
            parentIdentifier = ImmichFPIdentifier.uploadFolder(relativePath: parentPath).rawValue
        } else {
            parentIdentifier = ImmichFPIdentifier.uploadRaw
        }
        return ImmichProviderMetadata(
            identifier: ImmichFPIdentifier.uploadFolder(relativePath: relativePath).rawValue,
            parentIdentifier: parentIdentifier,
            assetId: nil,
            filename: name,
            isFolder: true,
            isVideo: false,
            fileSize: nil,
            creationDate: creationDate,
            modificationDate: modificationDate ?? creationDate,
            childCount: childCount,
            versionTag: "upload-folder-\(relativePath)-\(childCount ?? -1)"
        )
    }

    static func uploadReceiptMetadata(
        parentRawValue: String,
        receiptId: String,
        assetId: String?,
        filename: String,
        fileSize: Int64?,
        creationDate: Date?,
        modificationDate: Date?
    ) -> ImmichProviderMetadata {
        let identifier = ImmichFPIdentifier.uploadReceipt(parentRawValue: parentRawValue, receiptId: receiptId).rawValue
        let ext = (filename as NSString).pathExtension.lowercased()
        let isVideo = ["mp4", "mov", "avi", "m4v", "mkv", "webm", "mts", "m2ts", "3gp", "3gpp", "flv", "wmv", "mpeg", "mpg", "mpe", "vob", "insv", "m2t"].contains(ext)
        return ImmichProviderMetadata(
            identifier: identifier,
            parentIdentifier: parentRawValue,
            assetId: assetId,
            filename: filename,
            isFolder: false,
            isVideo: isVideo,
            fileSize: fileSize,
            creationDate: creationDate,
            modificationDate: modificationDate ?? creationDate,
            childCount: nil,
            versionTag: "receipt-\(receiptId)-\(fileSize ?? -1)-\(filename)"
        )
    }

    static func stableAssetBaseFilename(for asset: FPAssetDTO) -> String {
        let fallbackExt = asset.isVideo ? "mp4" : "jpg"
        let sanitized = sanitizeFilename(
            asset.originalFileName,
            fallback: "\(asset.id).\(fallbackExt)"
        )
        let cleanedBase = stripPhotoKitUUIDPrefix(sanitized)
        let datePrefix = extractDatePrefix(from: asset.fileCreatedAt)
        return "\(datePrefix) \(cleanedBase)".precomposedStringWithCanonicalMapping
    }

    static func yearMetadata(year: String, childCount: Int? = nil) -> ImmichProviderMetadata {
        folderMetadata(
            id: ImmichFPIdentifier.year(year).rawValue,
            parent: ImmichFPIdentifier.yearsRaw,
            name: year,
            childCount: childCount
        )
    }

    static func monthMetadata(yearMonth: String, childCount: Int? = nil) -> ImmichProviderMetadata {
        let year = String(yearMonth.prefix(4))
        let displayName: String
        if let date = monthParseFormatter.date(from: yearMonth) {
            let monthName = monthDisplayFormatter.string(from: date)
            displayName = "\(yearMonth) \(monthName)"
        } else {
            displayName = yearMonth
        }
        return folderMetadata(
            id: ImmichFPIdentifier.month(yearMonth).rawValue,
            parent: ImmichFPIdentifier.year(year).rawValue,
            name: displayName,
            childCount: childCount
        )
    }

    static func deduplicatedAlbumMetadata(from albums: [FPAlbumDTO]) -> [ImmichProviderMetadata] {
        var usedNames = Set<String>()
        return albums.sorted {
            $0.albumName.localizedCaseInsensitiveCompare($1.albumName) == .orderedAscending
        }.map { album in
            let safeBase = sanitizeFilename(album.albumName, fallback: "Album \(album.id.prefix(6))")
            let finalName = makeUniqueFilename(base: safeBase, id: album.id, isFolder: true, usedLowercasedNames: &usedNames)
            let updatedAt = parseISO8601(album.updatedAt)
            let createdAt = parseISO8601(album.createdAt)
            let version = "album-\(album.updatedAt ?? "0")-\(album.assetCount ?? 0)"
            return ImmichProviderMetadata(
                identifier: ImmichFPIdentifier.album(id: album.id).rawValue,
                parentIdentifier: ImmichFPIdentifier.albumsRaw,
                assetId: nil,
                filename: finalName,
                isFolder: true,
                isVideo: false,
                fileSize: nil,
                creationDate: createdAt,
                modificationDate: updatedAt ?? createdAt,
                childCount: album.assetCount,
                versionTag: version
            )
        }
    }

    static func deduplicatedPersonMetadata(
        from people: [FPPersonDTO],
        maxCount: Int = 30
    ) -> [ImmichProviderMetadata] {
        let visible = people.filter {
            $0.isHidden != true && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let indexedFavorites = visible.enumerated().filter { $0.element.isFavorite == true }
        let indexedOthers = visible.enumerated().filter { $0.element.isFavorite != true }

        let rankedFavorites = sortPeopleByRelevance(indexedFavorites)
        let rankedOthers = sortPeopleByRelevance(indexedOthers)

        let selected: [FPPersonDTO]
        if maxCount <= 0 {
            selected = rankedFavorites.isEmpty ? Array(rankedOthers.prefix(15)) : rankedFavorites
        } else {
            let targetTotal = max(maxCount, rankedFavorites.count)
            let remainingSlots = max(targetTotal - rankedFavorites.count, 0)
            selected = rankedFavorites + Array(rankedOthers.prefix(remainingSlots))
        }

        let width = max(2, String(selected.count).count)
        var usedNames = Set<String>()

        return selected.enumerated().map { index, person in
            let safeBase = sanitizeFilename(person.name, fallback: "Person \(person.id.prefix(6))")
            let rankStr = String(index + 1)
            let paddedRank = String(repeating: "0", count: max(0, width - rankStr.count)) + rankStr
            let rankedBase = "\(paddedRank) \(safeBase)"
            let finalName = makeUniqueFilename(
                base: rankedBase,
                id: person.id,
                isFolder: true,
                usedLowercasedNames: &usedNames
            )
            let rankDate = Date(timeIntervalSince1970: 1_700_000_000 - Double(index * 60))
            return ImmichProviderMetadata(
                identifier: ImmichFPIdentifier.person(id: person.id).rawValue,
                parentIdentifier: ImmichFPIdentifier.peopleRaw,
                assetId: nil,
                filename: finalName,
                isFolder: true,
                isVideo: false,
                fileSize: nil,
                creationDate: rankDate,
                modificationDate: rankDate,
                childCount: person.assetCount,
                versionTag: "person-r\(index + 1)-\(maxCount)-\(person.assetCount ?? 0)-\(finalName)"
            )
        }
    }

    private static func sortPeopleByRelevance(_ indexed: [(offset: Int, element: FPPersonDTO)]) -> [FPPersonDTO] {
        indexed.sorted { lhs, rhs in
            switch (lhs.element.assetCount, rhs.element.assetCount) {
            case (let l?, let r?) where l != r:
                return l > r
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    static func deduplicatedAssetMetadata(
        assets: [FPAssetDTO],
        parentIdentifier: String
    ) -> [ImmichProviderMetadata] {
        var usedNames = Set<String>()
        return deduplicatedAssetMetadata(
            assets: assets,
            parentIdentifier: parentIdentifier,
            usedLowercasedNames: &usedNames
        )
    }

    static func deduplicatedAssetMetadata(
        assets: [FPAssetDTO],
        parentIdentifier: String,
        usedLowercasedNames: inout Set<String>
    ) -> [ImmichProviderMetadata] {
        let visible = assets
            .filter { $0.isTrashed != true && $0.visibility != "hidden" }
            .enumerated()
            .sorted { lhs, rhs in
                let lhsDate = parseISO8601(lhs.element.fileCreatedAt)
                let rhsDate = parseISO8601(rhs.element.fileCreatedAt)
                switch (lhsDate, rhsDate) {
                case (let l?, let r?) where l != r:
                    return l > r
                case (.none, .some):
                    return false
                case (.some, .none):
                    return true
                default:
                    if lhs.element.fileCreatedAt != rhs.element.fileCreatedAt {
                        return lhs.element.fileCreatedAt > rhs.element.fileCreatedAt
                    }
                    return lhs.offset < rhs.offset
                }
            }
            .map(\.element)

        let width = max(3, String(visible.count).count)

        return visible.enumerated().map { index, asset in
            let fallbackExt = asset.isVideo ? "mp4" : "jpg"
            let sanitized = sanitizeFilename(
                asset.originalFileName,
                fallback: "\(asset.id).\(fallbackExt)"
            )
            let cleanedBase = stripPhotoKitUUIDPrefix(sanitized)
            let rankStr = String(index + 1)
            let paddedRank = String(repeating: "0", count: max(0, width - rankStr.count)) + rankStr
            let datePrefix = extractDatePrefix(from: asset.fileCreatedAt)
            let displayBase = "\(paddedRank) \(datePrefix) \(cleanedBase)"
            let finalName = makeUniqueFilename(
                base: displayBase,
                id: asset.id,
                isFolder: false,
                usedLowercasedNames: &usedLowercasedNames
            )
            return assetMetadata(
                from: asset,
                parentIdentifier: parentIdentifier,
                resolvedFilename: finalName
            )
        }
    }

    private static func stripPhotoKitUUIDPrefix(_ filename: String) -> String {
        guard let marker = filename.range(of: "_L0_001-") else {
            return filename
        }
        let remainder = String(filename[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? filename : remainder
    }

    private static func extractDatePrefix(from rawTimestamp: String) -> String {
        let rawDate = String(rawTimestamp.prefix(10))
        if rawDate.count == 10 {
            let chars = Array(rawDate)
            if chars[4] == "-", chars[7] == "-",
               chars[0...3].allSatisfy(\.isNumber),
               chars[5...6].allSatisfy(\.isNumber),
               chars[8...9].allSatisfy(\.isNumber) {
                return rawDate
            }
        }
        if let parsed = parseISO8601(rawTimestamp) {
            return dayDisplayFormatter.string(from: parsed)
        }
        return "0000-00-00"
    }

    static func assetMetadata(
        from asset: FPAssetDTO,
        parentIdentifier: String,
        resolvedFilename: String? = nil
    ) -> ImmichProviderMetadata {
        let fallbackExt = asset.isVideo ? "mp4" : "jpg"
        let filename = resolvedFilename ?? sanitizeFilename(asset.originalFileName, fallback: "\(asset.id).\(fallbackExt)")
        let created = parseISO8601(asset.fileCreatedAt)
        let modified = parseISO8601(asset.fileModifiedAt) ?? created
        let versionTag = "\(asset.fileModifiedAt)-\(asset.isEdited == true ? "1" : "0")-\(asset.exifInfo?.fileSizeInByte ?? -1)-\(filename)"
        return ImmichProviderMetadata(
            identifier: ImmichFPIdentifier.asset(parentRawValue: parentIdentifier, assetId: asset.id).rawValue,
            parentIdentifier: parentIdentifier,
            assetId: asset.id,
            filename: filename,
            isFolder: false,
            isVideo: asset.isVideo,
            fileSize: asset.exifInfo?.fileSizeInByte,
            creationDate: created,
            modificationDate: modified,
            childCount: nil,
            versionTag: versionTag
        )
    }

    static func sanitizeFilename(_ raw: String, fallback: String) -> String {
        let cleanedScalars = raw.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || scalar.value < 0x20 {
                return "-"
            }
            return Character(scalar)
        }
        let trimmed = String(cleanedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
            return fallback
        }
        return trimmed
    }

    static func makeUniqueFilename(
        base: String,
        id: String,
        isFolder: Bool,
        usedLowercasedNames: inout Set<String>
    ) -> String {
        let candidateLower = base.lowercased()
        if usedLowercasedNames.insert(candidateLower).inserted {
            return base
        }

        let shortId = String(id.prefix(6))
        let tagged = insertSuffix(" (\(shortId))", into: base, isFolder: isFolder)
        if usedLowercasedNames.insert(tagged.lowercased()).inserted {
            return tagged
        }

        var counter = 2
        while true {
            let numbered = insertSuffix(" (\(shortId)-\(counter))", into: base, isFolder: isFolder)
            if usedLowercasedNames.insert(numbered.lowercased()).inserted {
                return numbered
            }
            counter += 1
        }
    }

    private static func insertSuffix(_ suffix: String, into filename: String, isFolder: Bool) -> String {
        guard !isFolder else { return "\(filename)\(suffix)" }
        let ns = filename as NSString
        let ext = ns.pathExtension
        guard !ext.isEmpty else { return "\(filename)\(suffix)" }
        let stem = ns.deletingPathExtension
        return "\(stem)\(suffix).\(ext)"
    }

    private static func folderMetadata(
        id: String,
        parent: String,
        name: String,
        childCount: Int?
    ) -> ImmichProviderMetadata {
        ImmichProviderMetadata(
            identifier: id,
            parentIdentifier: parent,
            assetId: nil,
            filename: name,
            isFolder: true,
            isVideo: false,
            fileSize: nil,
            creationDate: nil,
            modificationDate: nil,
            childCount: childCount,
            versionTag: "folder-\(childCount ?? -1)-\(name)"
        )
    }
}

// MARK: - Metadaten-Cache (Memory + JSON im App-Group-Container)

/// Thread-sicherer Metadaten-Cache für `item(for:)` und kollisionsfreie Dateinamen.
final class ImmichFileProviderMetadataCache: @unchecked Sendable {
    static let shared = ImmichFileProviderMetadataCache(
        directoryURL: FileProviderSharedConfigStore.containerURL()
    )

    private struct ContainerCacheEntry {
        let items: [ImmichProviderMetadata]
        let nextCursor: String?
        let timestamp: Date
        let configUpdatedAt: Date?
    }

    private static let maxEntries = 20_000
    private static let maxContainerCacheEntries = 100
    private static let containerTTL: TimeInterval = 45
    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderCache")

    private let lock = NSLock()
    private var entries: [String: ImmichProviderMetadata] = [:]
    private var containerCache: [String: ContainerCacheEntry] = [:]
    private var lastConfigToken: String?
    private let fileURL: URL?
    private let persistQueue = DispatchQueue(label: "com.ralksta.immichmac.fp.metadatacache", qos: .utility)
    private var pendingPersist: DispatchWorkItem?

    init(directoryURL: URL?) {
        self.fileURL = directoryURL?.appendingPathComponent(
            FileProviderSharedConfigStore.metadataCacheFileName,
            isDirectory: false
        )
        loadFromDisk()
    }

    func item(for identifier: String) -> ImmichProviderMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return entries[identifier]
    }

    func cachedContainerPage(
        key: String,
        configUpdatedAt: Date?
    ) -> (items: [ImmichProviderMetadata], nextCursor: String?)? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = containerCache[key] else { return nil }
        guard entry.configUpdatedAt == configUpdatedAt,
              Date().timeIntervalSince(entry.timestamp) < Self.containerTTL else {
            containerCache.removeValue(forKey: key)
            return nil
        }
        return (entry.items, entry.nextCursor)
    }

    func storeContainerPage(
        key: String,
        items: [ImmichProviderMetadata],
        nextCursor: String?,
        configUpdatedAt: Date?
    ) {
        let now = Date()
        lock.lock()
        containerCache = containerCache.filter { _, entry in
            now.timeIntervalSince(entry.timestamp) < Self.containerTTL
        }
        containerCache[key] = ContainerCacheEntry(
            items: items,
            nextCursor: nextCursor,
            timestamp: now,
            configUpdatedAt: configUpdatedAt
        )
        if containerCache.count > Self.maxContainerCacheEntries {
            let overflow = containerCache.count - Self.maxContainerCacheEntries
            let oldestKeys = containerCache
                .sorted { $0.value.timestamp < $1.value.timestamp }
                .prefix(overflow)
                .map(\.key)
            for oldKey in oldestKeys {
                containerCache.removeValue(forKey: oldKey)
            }
        }
        lock.unlock()
    }

    func invalidateContainerCache() {
        lock.lock()
        containerCache.removeAll()
        lock.unlock()
    }

    func syncWithConfig(_ config: FileProviderSharedConfig?) {
        let token = config.map {
            "\($0.updatedAt.timeIntervalSince1970)-\($0.maxPeopleCount ?? 30)-\($0.uploadEnabled == true)-\($0.webLinksEnabled != false)"
        }
        lock.lock()
        guard lastConfigToken != token else {
            lock.unlock()
            return
        }
        lastConfigToken = token
        containerCache.removeAll()
        let personKeys = entries.keys.filter { $0.hasPrefix("folder:person:") }
        for key in personKeys {
            entries.removeValue(forKey: key)
        }
        let snapshot = entries
        lock.unlock()
        if !personKeys.isEmpty {
            schedulePersist(snapshot: snapshot)
        }
    }

    func children(inParent parentIdentifier: String) -> [ImmichProviderMetadata] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.filter { $0.parentIdentifier == parentIdentifier }
    }

    func remove(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        lock.lock()
        var removedAny = false
        for id in identifiers {
            if entries.removeValue(forKey: id) != nil {
                removedAny = true
            }
        }
        let snapshot = entries
        lock.unlock()
        if removedAny {
            schedulePersist(snapshot: snapshot)
        }
    }

    @discardableResult
    func replaceChildren(
        inParent parentIdentifier: String,
        with newItems: [ImmichProviderMetadata]
    ) -> [String] {
        let newIDs = Set(newItems.map(\.identifier))
        lock.lock()
        let removedIDs = entries.values
            .filter { $0.parentIdentifier == parentIdentifier && !newIDs.contains($0.identifier) }
            .map(\.identifier)
        for id in removedIDs {
            entries.removeValue(forKey: id)
        }
        for item in newItems {
            entries[item.identifier] = item
        }
        trimIfNeededLocked()
        let shouldPersist = !removedIDs.isEmpty || !newItems.isEmpty
        let snapshot = entries
        lock.unlock()
        if shouldPersist {
            schedulePersist(snapshot: snapshot)
        }
        return removedIDs
    }

    func store(_ metadata: ImmichProviderMetadata) {
        store([metadata])
    }

    func store(_ items: [ImmichProviderMetadata]) {
        guard !items.isEmpty else { return }
        lock.lock()
        for item in items {
            entries[item.identifier] = item
        }
        trimIfNeededLocked()
        let snapshot = entries
        lock.unlock()
        schedulePersist(snapshot: snapshot)
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        containerCache.removeAll()
        pendingPersist?.cancel()
        pendingPersist = nil
        lock.unlock()
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func trimIfNeededLocked() {
        guard entries.count > Self.maxEntries else { return }
        let overflow = entries.count - Self.maxEntries
        for key in entries.keys.prefix(overflow) {
            entries.removeValue(forKey: key)
        }
    }

    private func loadFromDisk() {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([String: ImmichProviderMetadata].self, from: data) {
            lock.lock()
            entries = decoded
            lock.unlock()
        }
    }

    private func schedulePersist(snapshot: [String: ImmichProviderMetadata]) {
        guard let fileURL else { return }
        lock.lock()
        pendingPersist?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.writeToDisk(snapshot: snapshot, fileURL: fileURL)
        }
        pendingPersist = work
        lock.unlock()
        persistQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func writeToDisk(snapshot: [String: ImmichProviderMetadata], fileURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = fileURL
            try? mutableURL.setResourceValues(values)
        } catch {
            Self.logger.debug("Metadaten-Cache konnte nicht geschrieben werden: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Thumbnail-Cache (Memory + Host-Nuke-Cache + App-Group)

/// Dreistufiger Thumbnail-Cache für die FileProvider-Extension:
/// 1. In-Memory `NSCache` (bis 64 MB)
/// 2. App-Group-Festplatten-Cache (`Thumbnails/`)
/// 3. Read-Through auf den bestehenden Nuke-Disk-Cache der Haupt-App (`com.immichmac.thumbnails/<sha1>`)
final class ImmichFileProviderThumbnailCache: @unchecked Sendable {
    static let shared = ImmichFileProviderThumbnailCache(
        appGroupCacheDirectoryURL: FileProviderSharedConfigStore.thumbnailCacheDirectoryURL()
    )

    #if os(iOS)
    static let defaultMaxMemoryCost = 12 * 1024 * 1024
    static let defaultMaxDiskBytes: Int64 = 50 * 1024 * 1024
    #else
    static let defaultMaxMemoryCost = 64 * 1024 * 1024
    static let defaultMaxDiskBytes: Int64 = 200 * 1024 * 1024
    #endif

    private let memoryCache = NSCache<NSString, NSData>()
    private let appGroupCacheDirectoryURL: URL?
    private let maxDiskBytes: Int64
    private let pruneIntervalWrites: Int
    private let writeLock = NSLock()
    private var writesSincePrune = 0

    init(
        appGroupCacheDirectoryURL: URL?,
        maxMemoryCost: Int = ImmichFileProviderThumbnailCache.defaultMaxMemoryCost,
        maxDiskBytes: Int64 = ImmichFileProviderThumbnailCache.defaultMaxDiskBytes,
        pruneIntervalWrites: Int = 50
    ) {
        self.appGroupCacheDirectoryURL = appGroupCacheDirectoryURL
        self.maxDiskBytes = maxDiskBytes
        self.pruneIntervalWrites = max(1, pruneIntervalWrites)
        self.memoryCache.totalCostLimit = maxMemoryCost
    }

    func cachedThumbnail(
        assetId: String,
        preview: Bool,
        config: FileProviderSharedConfig?
    ) -> Data? {
        let variant = preview ? "preview" : "thumb"
        let key = "\(assetId)_\(variant)" as NSString

        if let mem = memoryCache.object(forKey: key) {
            return mem as Data
        }

        if let diskURL = appGroupFileURL(assetId: assetId, variant: variant),
           let data = try? Data(contentsOf: diskURL),
           !data.isEmpty {
            memoryCache.setObject(data as NSData, forKey: key, cost: data.count)
            return data
        }

        if !preview,
           let hostData = lookupHostNukeThumbnail(assetId: assetId, config: config),
           !hostData.isEmpty {
            memoryCache.setObject(hostData as NSData, forKey: key, cost: hostData.count)
            return hostData
        }

        return nil
    }

    func storeThumbnail(_ data: Data, assetId: String, preview: Bool) {
        guard !data.isEmpty else { return }
        let variant = preview ? "preview" : "thumb"
        let key = "\(assetId)_\(variant)" as NSString
        memoryCache.setObject(data as NSData, forKey: key, cost: data.count)

        guard let diskURL = appGroupFileURL(assetId: assetId, variant: variant) else { return }
        let dir = diskURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: diskURL, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = diskURL
        try? mutableURL.setResourceValues(values)

        let shouldPrune: Bool = {
            writeLock.lock()
            defer { writeLock.unlock() }
            writesSincePrune += 1
            if writesSincePrune >= pruneIntervalWrites {
                writesSincePrune = 0
                return true
            }
            return false
        }()
        if shouldPrune {
            pruneDiskCacheIfNeeded()
        }
    }

    func pruneDiskCacheIfNeeded() {
        guard maxDiskBytes > 0, let dir = appGroupCacheDirectoryURL else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var files: [(url: URL, size: Int64, mtime: Date)] = []
        var totalSize: Int64 = 0
        for url in urls where url.pathExtension == "img" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let mtime = values?.contentModificationDate ?? .distantPast
            files.append((url: url, size: size, mtime: mtime))
            totalSize += size
        }

        guard totalSize > maxDiskBytes else { return }
        files.sort { $0.mtime < $1.mtime }
        for file in files {
            guard totalSize > maxDiskBytes else { break }
            try? fm.removeItem(at: file.url)
            totalSize -= file.size
        }
    }

    static func nukeCacheFilename(for urlString: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(urlString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func appGroupFileURL(assetId: String, variant: String) -> URL? {
        guard let dir = appGroupCacheDirectoryURL else { return nil }
        let safeId = ImmichProviderItemBuilder.sanitizeFilename(assetId, fallback: "asset")
        return dir.appendingPathComponent("\(safeId)_\(variant).img", isDirectory: false)
    }

    private func lookupHostNukeThumbnail(assetId: String, config: FileProviderSharedConfig?) -> Data? {
        guard let config else { return nil }
        let hostCachePath = (config.hostThumbnailCachePath?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? "/Users/\(NSUserName())/Library/Caches/com.immichmac.thumbnails"
        let hostDir = URL(fileURLWithPath: hostCachePath, isDirectory: true)

        var baseCandidates: [URL] = []
        if let primary = FileProviderSharedConfig.normalizeServerURL(config.serverURL) {
            baseCandidates.append(primary)
        }
        if let active = config.activeServerURL.flatMap(FileProviderSharedConfig.normalizeServerURL),
           !baseCandidates.contains(active) {
            baseCandidates.append(active)
        }

        for baseURL in baseCandidates {
            let urlStrings = [
                "\(baseURL.absoluteString)/api/assets/\(assetId)/thumbnail?size=thumbnail&edited=true",
                "\(baseURL.absoluteString)/api/assets/\(assetId)/thumbnail?size=thumbnail",
            ]
            for urlString in urlStrings {
                let hashName = Self.nukeCacheFilename(for: urlString)
                let candidateURL = hostDir.appendingPathComponent(hashName, isDirectory: false)
                if let data = try? Data(contentsOf: candidateURL), !data.isEmpty {
                    return data
                }
            }
        }
        return nil
    }
}
