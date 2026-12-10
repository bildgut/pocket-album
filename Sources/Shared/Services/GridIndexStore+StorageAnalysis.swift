import Foundation
import SQLite3

extension GridIndexStore {

    // MARK: - Speicherplatz-Analyse

    /// Berechnet den Speicherverbrauch nach Medienart direkt aus `grid_assets`.
    ///
    /// Stapel-Kinder (`isStackChild = 1`, z. B. RAW neben JPEG) werden bewusst
    /// mitgezählt — beide Dateien belegen realen Speicherplatz auf dem Server.
    func loadStorageOverview(includeArchived: Bool = false) -> StorageOverview {
        var counts: [StorageMediaCategory: Int] = [:]
        var bytesByCategory: [StorageMediaCategory: Int64] = [:]
        var totalAssets = 0
        var totalBytes: Int64 = 0
        var assetsWithoutSize = 0

        readQueue.sync {
            guard let db = readDB else { return }
            let archiveClause = includeArchived ? "" : "AND isArchived = 0 "
            let sql = """
                SELECT type, originalFileName, fileSizeInByte
                FROM grid_assets
                WHERE isTrashed = 0 AND isHidden = 0 \(archiveClause)
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            while sqlite3_step(stmt) == SQLITE_ROW {
                let typeRaw = columnText(stmt, 0)
                let fileName = columnText(stmt, 1)
                let sizeOpt = columnOptionalInt(stmt, 2)
                let category = StorageMediaCategory.classify(typeRaw: typeRaw, fileName: fileName)

                totalAssets += 1
                counts[category, default: 0] += 1

                if let size = sizeOpt, size > 0 {
                    let b = Int64(size)
                    bytesByCategory[category, default: 0] += b
                    totalBytes += b
                } else {
                    assetsWithoutSize += 1
                }
            }
        }

        let categories = StorageMediaCategory.allCases.map { cat in
            StorageCategoryStats(
                category: cat,
                count: counts[cat] ?? 0,
                totalBytes: bytesByCategory[cat] ?? 0
            )
        }
        return StorageOverview(
            totalBytes: totalBytes,
            totalAssets: totalAssets,
            assetsWithoutSize: assetsWithoutSize,
            categories: categories
        )
    }

    /// Liefert die größten Assets aus `grid_assets`, absteigend nach `fileSizeInByte`.
    ///
    /// - Parameters:
    ///   - category: Optionaler Filter auf eine Medienart (`nil` = alle).
    ///   - minBytes: Mindestgröße in Bytes (`0` = alle mit bekannter Größe).
    ///   - includeArchived: Archivierte Assets einschließen.
    ///   - limit: Obergrenze der gelieferten Einträge.
    func loadLargestAssets(
        category: StorageMediaCategory? = nil,
        minBytes: Int64 = 0,
        includeArchived: Bool = false,
        limit: Int = 500
    ) -> [Asset] {
        var result: [Asset] = []
        let clampedLimit = max(1, limit)
        result.reserveCapacity(min(clampedLimit, 500))

        readQueue.sync {
            guard let db = readDB else { return }
            let archiveClause = includeArchived ? "" : "AND isArchived = 0 "
            let typeClause: String
            switch category {
            case .videos:
                typeClause = "AND type = 'VIDEO' "
            case .raw, .photos:
                typeClause = "AND type = 'IMAGE' "
            case .other:
                typeClause = "AND type NOT IN ('VIDEO', 'IMAGE') "
            case nil:
                typeClause = ""
            }

            // Für `.raw` und `.photos` entscheidet die Dateiendung in Swift
            // (`MediaType.isRawFile`), daher kein SQL-LIMIT bei diesen beiden Filtern —
            // wir brechen ab, sobald `clampedLimit` Treffer gesammelt sind.
            let needsPostFilter = (category == .raw || category == .photos)
            let limitClause = needsPostFilter ? "" : "LIMIT ?"
            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isHidden = 0 \(archiveClause)\(typeClause)
                  AND fileSizeInByte IS NOT NULL AND fileSizeInByte >= ?
                ORDER BY fileSizeInByte DESC, fileCreatedAt DESC
                \(limitClause)
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int64(stmt, 1, max(1, minBytes))
            if !needsPostFilter {
                sqlite3_bind_int64(stmt, 2, Int64(clampedLimit))
            }

            while sqlite3_step(stmt) == SQLITE_ROW {
                if needsPostFilter {
                    let fileName = columnText(stmt, 11)
                    let isRaw = MediaType.isRawFile(fileName: fileName, path: nil)
                    if category == .raw && !isRaw { continue }
                    if category == .photos && isRaw { continue }
                }
                result.append(assetFromRow(stmt))
                if result.count >= clampedLimit { break }
            }
        }
        return result
    }
}

// MARK: - Speicherplatz-Analyse Typen

/// Medien-Kategorie für die Speicherplatz-Übersicht.
enum StorageMediaCategory: String, CaseIterable, Identifiable, Sendable {
    case videos = "Videos"
    case raw    = "RAW"
    case photos = "Fotos"
    case other  = "Sonstige"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .videos: return "video.fill"
        case .raw:    return "r.square.fill"
        case .photos: return "photo.fill"
        case .other:  return "doc.fill"
        }
    }

    static func classify(typeRaw: String, fileName: String) -> StorageMediaCategory {
        if typeRaw == AssetType.video.rawValue {
            return .videos
        }
        if typeRaw == AssetType.image.rawValue {
            return MediaType.isRawFile(fileName: fileName, path: nil) ? .raw : .photos
        }
        return .other
    }
}

/// Aggregierte Speicherdaten für eine einzelne Medien-Kategorie.
struct StorageCategoryStats: Sendable, Equatable, Identifiable {
    let category: StorageMediaCategory
    let count: Int
    let totalBytes: Int64

    var id: StorageMediaCategory { category }
}

/// Gesamtergebnis der lokalen Speicherplatz-Analyse.
struct StorageOverview: Sendable, Equatable {
    let totalBytes: Int64
    let totalAssets: Int
    let assetsWithoutSize: Int
    let categories: [StorageCategoryStats]

    func fraction(for category: StorageMediaCategory) -> Double {
        guard totalBytes > 0,
              let stat = categories.first(where: { $0.category == category }) else {
            return 0
        }
        return Double(stat.totalBytes) / Double(totalBytes)
    }
}
