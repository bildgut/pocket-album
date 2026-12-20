import Foundation

/// A detected face bounding box associated with a person on an asset.
struct AssetFace: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let imageHeight: Int
    let imageWidth: Int
    let boundingBoxX1: Int
    let boundingBoxX2: Int
    let boundingBoxY1: Int
    let boundingBoxY2: Int
    let sourceType: String?

    init(
        id: String,
        imageHeight: Int,
        imageWidth: Int,
        boundingBoxX1: Int,
        boundingBoxX2: Int,
        boundingBoxY1: Int,
        boundingBoxY2: Int,
        sourceType: String? = nil
    ) {
        self.id = id
        self.imageHeight = imageHeight
        self.imageWidth = imageWidth
        self.boundingBoxX1 = boundingBoxX1
        self.boundingBoxX2 = boundingBoxX2
        self.boundingBoxY1 = boundingBoxY1
        self.boundingBoxY2 = boundingBoxY2
        self.sourceType = sourceType
    }
}

/// A recognized person/face cluster from Immich.
struct Person: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let birthDate: String?
    let thumbnailPath: String?
    let isHidden: Bool?
    let isFavorite: Bool?

    /// Number of assets containing this person
    let assetCount: Int?
    let faces: [AssetFace]?

    enum CodingKeys: String, CodingKey {
        case id, name, birthDate, thumbnailPath, isHidden, isFavorite, assetCount, faces
    }

    init(
        id: String,
        name: String,
        birthDate: String?,
        thumbnailPath: String?,
        isHidden: Bool?,
        isFavorite: Bool?,
        assetCount: Int?,
        faces: [AssetFace]? = nil
    ) {
        self.id = id
        self.name = name
        self.birthDate = birthDate
        self.thumbnailPath = thumbnailPath
        self.isHidden = isHidden
        self.isFavorite = isFavorite
        self.assetCount = assetCount
        self.faces = faces
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        birthDate = try c.decodeIfPresent(String.self, forKey: .birthDate)
        thumbnailPath = try c.decodeIfPresent(String.self, forKey: .thumbnailPath)
        isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite)
        assetCount = try c.decodeIfPresent(Int.self, forKey: .assetCount)
        faces = try c.decodeIfPresent([AssetFace].self, forKey: .faces)
    }

    var displayName: String {
        name.isEmpty ? "Unbenannt" : name
    }
}

/// Response wrapper for people list
struct PeopleResponse: Decodable {
    let total: Int
    let people: [Person]
    let hidden: Int?
    let hasNextPage: Bool?
}

/// Antwort der Bulk-Endpunkte: pro ID ein eigenes Ergebnis.
///
/// Ein Merge kann **teilweise** gelingen — ein reiner Statuscode-Check würde einen
/// halb durchgelaufenen Merge als vollen Erfolg melden.
struct BulkIdResponse: Decodable {
    let id: String
    let success: Bool
    let error: String?
}

/// Drei Zustände für das Geburtsdatum.
///
/// Mit einem schlichten `Date?` ließe sich „Feld weglassen" nicht von „auf null setzen"
/// unterscheiden — der Fehler, nach dem sich ein einmal gesetztes Geburtsdatum nie
/// wieder löschen lässt.
enum PersonBirthDateUpdate: Equatable {
    case unchanged
    case clear
    case set(Date)

    /// `en_US_POSIX` fixiert das Format gegen fremde Gebietsschemata.
    ///
    /// Die Zeitzone ist bewusst die **lokale**, nicht UTC: `birthDate` ist ein reines
    /// Kalenderdatum ohne Uhrzeit, und die Datumsauswahl liefert lokale Mitternacht.
    /// In UTC formatiert würde daraus östlich von Greenwich der Vortag — ein am 5. Juni
    /// gewählter Geburtstag käme als 4. Juni auf dem Server an.
    private static var formatter: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    /// Wert für den JSON-Body, oder `nil` wenn das Feld ganz entfallen soll.
    var jsonValue: Any? {
        switch self {
        case .unchanged:    return nil
        case .clear:        return NSNull()
        case .set(let date): return Self.formatter.string(from: date)
        }
    }

    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return formatter.date(from: String(raw.prefix(10)))
    }
}
