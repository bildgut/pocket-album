import Foundation
import SQLite3

extension GridIndexStore {

    // MARK: - Apple Photos View Mode Data (Years & Months)

    /// Lädt alle Jahre mit Gesamtzahl und dem besten Cover-Foto direkt aus SQLite.
    /// Läuft über den gesamten Datenbestand (z. B. 111.000 Fotos) in < 10 ms,
    /// ohne dass alle Assets in den RAM geladen werden müssen.
    func loadYearOverview() -> [(year: String, totalCount: Int, coverAsset: Asset)] {
        var results: [(year: String, totalCount: Int, coverAsset: Asset)] = []
        readQueue.sync {
            guard let db = readDB else { return }

            let groupSQL = """
                SELECT substr(fileCreatedAt, 1, 4) AS yr, count(*) AS total
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                GROUP BY yr
                ORDER BY yr DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, groupSQL, -1, &stmt, nil) == SQLITE_OK else { return }
            var yearCounts: [(year: String, count: Int)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let yr = columnText(stmt, 0)
                let total = Int(sqlite3_column_int(stmt, 1))
                if yr.count == 4 && yr != "0000" {
                    yearCounts.append((year: yr, count: total))
                }
            }
            sqlite3_finalize(stmt)

            // Bereichsabfrage (`fileCreatedAt >= ? AND fileCreatedAt < ?`), damit SQLite
            // `idx_grid_visible` direkt eingrenzt statt für jedes Jahr alle sichtbaren
            // Zeilen vollständig zu scannen (`substr(...) = ?` nutzt den B-Baum nicht).
            let coverSQL = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE fileCreatedAt >= ? AND fileCreatedAt < ?
                  AND substr(fileCreatedAt, 1, 4) = ?
                  AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                ORDER BY isFavorite DESC, (latitude IS NOT NULL) DESC, fileCreatedAt DESC
                LIMIT 1
            """
            var coverStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, coverSQL, -1, &coverStmt, nil) == SQLITE_OK {
                for item in yearCounts {
                    sqlite3_reset(coverStmt)
                    bindText(coverStmt, 1, item.year)
                    bindText(coverStmt, 2, item.year + "\u{FFFF}")
                    bindText(coverStmt, 3, item.year)
                    if sqlite3_step(coverStmt) == SQLITE_ROW {
                        let asset = assetFromRow(coverStmt)
                        results.append((year: item.year, totalCount: item.count, coverAsset: asset))
                    }
                }
                sqlite3_finalize(coverStmt)
            }
        }
        return results
    }

    /// Lädt alle Monate mit Gesamtzahl und bis zu 12 Top-Kandidaten für die Magazin-Collage.
    func loadMonthOverview() -> [(monthKey: String, totalCount: Int, candidateAssets: [Asset])] {
        var results: [(monthKey: String, totalCount: Int, candidateAssets: [Asset])] = []
        readQueue.sync {
            guard let db = readDB else { return }

            let groupSQL = """
                SELECT substr(fileCreatedAt, 1, 7) AS mo, count(*) AS total
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                GROUP BY mo
                ORDER BY mo DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, groupSQL, -1, &stmt, nil) == SQLITE_OK else { return }
            var monthCounts: [(month: String, count: Int)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let mo = columnText(stmt, 0)
                let total = Int(sqlite3_column_int(stmt, 1))
                if mo.count == 7 {
                    monthCounts.append((month: mo, count: total))
                }
            }
            sqlite3_finalize(stmt)

            // Bereichsabfrage über `fileCreatedAt`, damit SQLite im Index `idx_grid_visible`
            // direkt in den jeweiligen Monat springt, statt bei 300+ Monaten jedes Mal
            // die gesamte Tabelle zu durchsuchen (~2,2 s → ~50 ms bei 112 000 Fotos).
            let candSQL = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE fileCreatedAt >= ? AND fileCreatedAt < ?
                  AND substr(fileCreatedAt, 1, 7) = ?
                  AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                ORDER BY isFavorite DESC, (latitude IS NOT NULL) DESC, fileCreatedAt DESC
                LIMIT 12
            """
            var candStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, candSQL, -1, &candStmt, nil) == SQLITE_OK {
                for item in monthCounts {
                    sqlite3_reset(candStmt)
                    bindText(candStmt, 1, item.month)
                    bindText(candStmt, 2, item.month + "\u{FFFF}")
                    bindText(candStmt, 3, item.month)
                    var cands: [Asset] = []
                    while sqlite3_step(candStmt) == SQLITE_ROW {
                        cands.append(assetFromRow(candStmt))
                    }
                    results.append((monthKey: item.month, totalCount: item.count, candidateAssets: cands))
                }
                sqlite3_finalize(candStmt)
            }
        }
        return results
    }

    /// Offset des ersten sichtbaren Assets mit fileCreatedAt <= iso in der Timeline (absteigend sortiert).
    func offsetOfDate(_ iso: String) -> Int? {
        var offset: Int?
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT count(*)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                  AND fileCreatedAt > ?
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, iso)
            if sqlite3_step(stmt) == SQLITE_ROW {
                offset = Int(sqlite3_column_int64(stmt, 0))
            }
        }
        return offset
    }

    /// Offset eines sichtbaren Assets anhand seiner ID in der Timeline.
    func offsetOfAsset(id: String) -> Int? {
        var offset: Int?
        readQueue.sync {
            guard let db = readDB else { return }
            let sqlDate = "SELECT fileCreatedAt FROM grid_assets WHERE id = ? AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0"
            var stmtDate: OpaquePointer?
            guard sqlite3_prepare_v2(db, sqlDate, -1, &stmtDate, nil) == SQLITE_OK else { return }
            bindText(stmtDate, 1, id)
            guard sqlite3_step(stmtDate) == SQLITE_ROW else {
                sqlite3_finalize(stmtDate)
                return
            }
            let iso = columnText(stmtDate, 0)
            sqlite3_finalize(stmtDate)

            let sql = """
                SELECT count(*)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                  AND (fileCreatedAt > ? OR (fileCreatedAt = ? AND id > ?))
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, iso)
            bindText(stmt, 2, iso)
            bindText(stmt, 3, id)
            if sqlite3_step(stmt) == SQLITE_ROW {
                offset = Int(sqlite3_column_int64(stmt, 0))
            }
        }
        return offset
    }

    /// Lädt die Aufnahmen für „An diesem Tag" direkt aus SQLite (MM-dd um das heutige Datum in früheren Jahren).
    func loadOnThisDay(now: Date = Date()) -> [Asset] {
        let cal = Calendar.current
        let thisYear = String(cal.component(.year, from: now))
        let dates: [String] = (-1...1).compactMap { offset in
            guard let d = cal.date(byAdding: .day, value: offset, to: now) else { return nil }
            let m = String(format: "%02d", cal.component(.month, from: d))
            let day = String(format: "%02d", cal.component(.day, from: d))
            return "\(m)-\(day)"
        }
        guard !dates.isEmpty else { return [] }

        var results: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let placeholders = Array(repeating: "?", count: dates.count).joined(separator: ",")
            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                  AND substr(fileCreatedAt, 1, 4) != ?
                  AND substr(fileCreatedAt, 6, 5) IN (\(placeholders))
                ORDER BY fileCreatedAt DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            bindText(stmt, 1, thisYear)
            for (idx, d) in dates.enumerated() {
                bindText(stmt, Int32(2 + idx), d)
            }

            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(assetFromRow(stmt))
            }
        }
        return results
    }

    /// Delete the entire grid index (for full re-sync).

    func deleteAll() {
        writeQueue.sync {
            guard db != nil else { return }
            exec("DELETE FROM grid_assets")
        }
    }

    /// Schneller SQLite-Lookup für den lokalen Abgleich bei Apple-Photos-, Album- und
    /// Favoriten-Sync. Spart das Materialisieren von 100 000+ `CachedAsset`-Objekten
    /// über SwiftData sowie tausende Einzel-HTTP-Requests gegen den Server.
    ///
    /// - Returns:
    ///   - `byFilename`: `originalFileName → [(id, createdAt)]` (inklusive Papierkorb)
    ///   - `activeIds`: alle nicht gelöschten Asset-IDs (`isTrashed = 0`)
    ///   - `favoriteIds`: alle aktiven Favoriten-IDs (`isFavorite = 1 AND isTrashed = 0`)
    func loadLocalSyncLookup() -> (
        byFilename: [String: [(id: String, createdAt: String)]],
        activeIds: Set<String>,
        favoriteIds: Set<String>
    ) {
        var byFilename: [String: [(id: String, createdAt: String)]] = [:]
        var activeIds = Set<String>()
        var favoriteIds = Set<String>()

        readQueue.sync {
            guard let db = readDB else { return }
            let sql = "SELECT id, originalFileName, fileCreatedAt, isTrashed, isFavorite FROM grid_assets"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            byFilename.reserveCapacity(64_000)
            activeIds.reserveCapacity(64_000)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = columnText(stmt, 0)
                let filename = columnText(stmt, 1)
                let createdAt = columnText(stmt, 2)
                let isTrashed = sqlite3_column_int(stmt, 3) != 0
                let isFavorite = sqlite3_column_int(stmt, 4) != 0

                if !filename.isEmpty {
                    byFilename[filename, default: []].append((id, createdAt))
                }
                if !isTrashed {
                    activeIds.insert(id)
                    if isFavorite {
                        favoriteIds.insert(id)
                    }
                }
            }
        }
        return (byFilename, activeIds, favoriteIds)
    }

    // `populateFromSwiftData(modelContext:)` stand hier: eine „einmalige Migration",
    // die seit ihrem Einführungs-Commit (4b5095d) nie aufgerufen wurde. Gefüllt wird
    // der Index tatsächlich über `upsertFromCache` aus `AssetRepository` und über die
    // Sync-Upserts.
    //
    // Entfernt, weil ihr Wächter `guard existingCount == 0 else { return } // Already
    // populated` beim Lesen eine Zusicherung suggeriert, die es nicht gibt — „Index
    // nicht leer" hieße dort „Index vollständig". Beim Durchsehen der Schreibpfade
    // habe ich genau daraus beinahe einen Fehlerbefund abgeleitet, bevor auffiel, dass
    // die Funktion tot ist.
}
