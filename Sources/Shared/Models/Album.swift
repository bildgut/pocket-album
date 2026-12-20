import Foundation

struct AlbumOwner: Codable, Hashable, Sendable {
    let id: String
    let name: String?
}

struct Album: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let albumName: String
    let description: String?
    let createdAt: String
    let updatedAt: String
    let startDate: String?
    let endDate: String?
    let assetCount: Int
    let albumThumbnailAssetId: String?
    let shared: Bool?
    let hasSharedLink: Bool?
    let owner: AlbumOwner?
    let isPinned: Bool

    /// Computed: true if the album is shared (with users or via link)
    var isShared: Bool {
        (shared ?? false) || (hasSharedLink ?? false)
    }

    enum CodingKeys: String, CodingKey {
        case id, albumName, description, createdAt, updatedAt, startDate, endDate, assetCount, albumThumbnailAssetId, shared, isShared, hasSharedLink, owner, isPinned
    }

    init(id: String, albumName: String, description: String?, createdAt: String, updatedAt: String, startDate: String?, endDate: String?, assetCount: Int, albumThumbnailAssetId: String?, shared: Bool?, hasSharedLink: Bool?, owner: AlbumOwner?, isPinned: Bool = false) {
        self.id = id
        self.albumName = albumName
        self.description = description
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startDate = startDate
        self.endDate = endDate
        self.assetCount = assetCount
        self.albumThumbnailAssetId = albumThumbnailAssetId
        self.shared = shared
        self.hasSharedLink = hasSharedLink
        self.owner = owner
        self.isPinned = isPinned
    }

    func withPinned(_ pinned: Bool) -> Album {
        Album(
            id: id,
            albumName: albumName,
            description: description,
            createdAt: createdAt,
            updatedAt: updatedAt,
            startDate: startDate,
            endDate: endDate,
            assetCount: assetCount,
            albumThumbnailAssetId: albumThumbnailAssetId,
            shared: shared,
            hasSharedLink: hasSharedLink,
            owner: owner,
            isPinned: pinned
        )
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        albumName = try container.decode(String.self, forKey: .albumName)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        startDate = try container.decodeIfPresent(String.self, forKey: .startDate)
        endDate = try container.decodeIfPresent(String.self, forKey: .endDate)
        assetCount = try container.decode(Int.self, forKey: .assetCount)
        albumThumbnailAssetId = try container.decodeIfPresent(String.self, forKey: .albumThumbnailAssetId)
        
        let sharedVal = try container.decodeIfPresent(Bool.self, forKey: .shared)
        let isSharedVal = try container.decodeIfPresent(Bool.self, forKey: .isShared)
        shared = isSharedVal ?? sharedVal
        
        hasSharedLink = try container.decodeIfPresent(Bool.self, forKey: .hasSharedLink)
        owner = try container.decodeIfPresent(AlbumOwner.self, forKey: .owner)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(albumName, forKey: .albumName)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(startDate, forKey: .startDate)
        try container.encodeIfPresent(endDate, forKey: .endDate)
        try container.encode(assetCount, forKey: .assetCount)
        try container.encodeIfPresent(albumThumbnailAssetId, forKey: .albumThumbnailAssetId)
        try container.encodeIfPresent(shared, forKey: .shared)
        try container.encodeIfPresent(hasSharedLink, forKey: .hasSharedLink)
        try container.encodeIfPresent(owner, forKey: .owner)
        try container.encode(isPinned, forKey: .isPinned)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: Album, rhs: Album) -> Bool {
        lhs.id == rhs.id
    }

    /// Ob dieses Album ein gespiegeltes Smart Album ist.
    /// Auf dem Server tragen gespiegelte Smart Alben das Präfix „✦ “ (U+2726 + Leerzeichen)
    /// oder beginnen mit dem Zeichen „✦“.
    var isSmartAlbum: Bool {
        albumName.hasPrefix("✦ ") || albumName.hasPrefix("✦")
    }
}

struct AlbumDetail: Codable, Identifiable, Sendable {
    let id: String
    let albumName: String
    let description: String?
    let assetCount: Int
    var assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case id, albumName, description, assetCount, assets
    }

    init(id: String, albumName: String, description: String?, assetCount: Int, assets: [Asset]) {
        self.id = id
        self.albumName = albumName
        self.description = description
        self.assetCount = assetCount
        self.assets = assets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        albumName = try container.decode(String.self, forKey: .albumName)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        assetCount = try container.decode(Int.self, forKey: .assetCount)
        assets = (try? container.decode([Asset].self, forKey: .assets)) ?? []
    }
}

// MARK: - Smart Album Detection & Filtering

extension Album {
    /// Präfix für auf den Immich-Server gespiegelte Smart Alben (U+2726 "✦ ").
    static let smartAlbumMirrorPrefix = "✦ "

    /// Prüft, ob dieses Album ein gespiegeltes Smart Album ist.
    /// Erkennbar am einheitlichen Präfix ("✦ ") oder an einer bekannten Server-Spiegel-ID.
    func isSmartAlbum(mirroredIds: Set<String> = []) -> Bool {
        albumName.hasPrefix(Album.smartAlbumMirrorPrefix) || mirroredIds.contains(id)
    }
}

extension Array where Element == Album {
    /// Filtert alle gespiegelten Smart Alben heraus, sodass nur reguläre, manuell befüllbare Alben übrig bleiben.
    func excludingSmartAlbums(mirroredIds: Set<String> = []) -> [Album] {
        filter { !$0.isSmartAlbum(mirroredIds: mirroredIds) }
    }
}
