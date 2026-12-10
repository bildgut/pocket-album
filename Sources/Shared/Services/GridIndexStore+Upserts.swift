import Foundation
import SQLite3
import SwiftData

extension GridIndexStore {

    // MARK: - Upserts
    //
    // Grundregel für alle drei Upserts: Jeder Schreiber aktualisiert nur die Spalten,
    // die seine Quelle tatsächlich trägt. Was die Quelle nicht kennt, bleibt beim
    // Bestandswert stehen — deshalb ON CONFLICT DO UPDATE statt INSERT OR REPLACE.
    // REPLACE löschte die Zeile und legte sie neu an; alles, was die Quelle nicht
    // kennt, wurde dabei still auf NULL gesetzt.

    /// Batch upsert assets into the grid index within a single transaction.
    /// Quelle: API-`Asset`. `visibility == .hidden` wird beim INSERT gebunden; im UPDATE bleibt `isHidden` unverändert, um einen vom Sync gesetzten Wert nicht zu überschreiben.
    func upsert(_ assets: [Asset]) {
        guard !assets.isEmpty else { return }
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = """
                INSERT INTO grid_assets
                (id, type, fileCreatedAt, isFavorite, isArchived, isTrashed, isHidden,
                 duration, thumbhash, width, height, originalFileName, fileModifiedAt, lensModel, cameraModel,
                 city, country, livePhotoVideoId, latitude, longitude, cameraMake, fileSizeInByte, checksum,
                 stackId, isStackChild, stackBadgeText, rating)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    type             = excluded.type,
                    fileCreatedAt    = excluded.fileCreatedAt,
                    isFavorite       = excluded.isFavorite,
                    isArchived       = excluded.isArchived,
                    isTrashed        = excluded.isTrashed,
                    duration         = excluded.duration,
                    thumbhash        = excluded.thumbhash,
                    width            = excluded.width,
                    height           = excluded.height,
                    originalFileName = excluded.originalFileName,
                    fileModifiedAt   = excluded.fileModifiedAt,
                    lensModel        = excluded.lensModel,
                    cameraModel      = excluded.cameraModel,
                    city             = excluded.city,
                    country          = excluded.country,
                    livePhotoVideoId = excluded.livePhotoVideoId,
                    latitude         = excluded.latitude,
                    longitude        = excluded.longitude,
                    cameraMake       = excluded.cameraMake,
                    fileSizeInByte   = excluded.fileSizeInByte,
                    -- Polling-Antworten ohne checksum dürfen die Stream-Checksum nicht löschen.
                    checksum         = COALESCE(excluded.checksum, grid_assets.checksum),
                    stackId          = COALESCE(excluded.stackId, grid_assets.stackId),
                    isStackChild     = CASE WHEN excluded.stackId IS NOT NULL THEN excluded.isStackChild ELSE grid_assets.isStackChild END,
                    stackBadgeText   = COALESCE(excluded.stackBadgeText, grid_assets.stackBadgeText),
                    rating           = excluded.rating
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for asset in assets {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                bindText(stmt, 1, asset.id)
                bindText(stmt, 2, asset.type.rawValue)
                bindText(stmt, 3, asset.fileCreatedAt)
                sqlite3_bind_int(stmt, 4, asset.isFavorite ? 1 : 0)
                sqlite3_bind_int(stmt, 5, asset.isArchived ? 1 : 0)
                sqlite3_bind_int(stmt, 6, asset.isTrashed ? 1 : 0)
                sqlite3_bind_int(stmt, 7, (asset.visibility == .hidden) ? 1 : 0)
                bindOptionalText(stmt, 8, asset.duration)
                bindOptionalText(stmt, 9, asset.thumbhash)
                bindOptionalInt(stmt, 10, asset.effectiveWidth)
                bindOptionalInt(stmt, 11, asset.effectiveHeight)
                bindText(stmt, 12, asset.originalFileName)
                bindText(stmt, 13, asset.fileModifiedAt)
                bindOptionalText(stmt, 14, asset.exifInfo?.lensModel)
                bindOptionalText(stmt, 15, asset.exifInfo?.model)
                bindOptionalText(stmt, 16, asset.exifInfo?.city)
                bindOptionalText(stmt, 17, asset.exifInfo?.country)
                bindOptionalText(stmt, 18, asset.livePhotoVideoId)
                bindOptionalDouble(stmt, 19, asset.exifInfo?.latitude)
                bindOptionalDouble(stmt, 20, asset.exifInfo?.longitude)
                bindOptionalText(stmt, 21, asset.exifInfo?.make)
                bindOptionalInt(stmt, 22, asset.exifInfo?.fileSizeInByte)
                bindOptionalText(stmt, 23, asset.checksum)
                bindOptionalText(stmt, 24, asset.stackId)
                sqlite3_bind_int(stmt, 25, asset.isStackChild ? 1 : 0)
                bindOptionalText(stmt, 26, asset.stackBadgeText)
                bindOptionalInt(stmt, 27, RatingShortcut.normalizedRating(asset.exifInfo?.rating ?? 0))

                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Wie ``upsert(_:)``, vermerkt zusätzlich `exifCheckedAt`.
    ///
    /// **Vorbedingung:** Die Assets stammen aus einem Abruf mit `withExif: true`. Nur
    /// dann trägt der Vermerk seine Bedeutung — „wir haben den Server nach EXIF
    /// gefragt" —, und nur dann gilt danach die Invariante
    /// `exifCheckedAt IS NOT NULL ⟹ EXIF-Spalten autoritativ`.
    ///
    /// Diese Regel steht schon in der v7-Migration: Sie stempelt Zeilen, die EXIF
    /// tragen, nachträglich als geprüft. Der Einfügepfad wandte sie nicht an — nur
    /// der damalige `SyncEngine.exifCatchUp` markierte, und das sah ausschließlich
    /// IDs aus dem Stream-Delta. Inzwischen markiert `AssetExifsV1` im Sync-Stream
    /// direkt (`updateExifFromSync`). Für eine frische Installation hieß das damals: 155 000 mit EXIF geholte
    /// Zeilen, keine einzige markiert. Der Geo-Scan liest nur Zeilen mit gesetztem
    /// Vermerk und fand nichts; Duplikatsuche und GPS-Ergänzen meldeten die volle
    /// Bibliothek als „EXIF ausstehend"; und die EXIF-Reparatur hätte genau die Seiten
    /// erneut geholt, die der Erstsync gerade geholt hatte.
    func upsertFromExifFetch(_ assets: [Asset]) {
        guard !assets.isEmpty else { return }
        upsert(assets)
        markExifChecked(ids: assets.map(\.id))
    }

    /// Batch upsert from CachedAsset objects (used during sync).
    /// Quelle: `CachedAsset` aus SwiftData. Kennt alle Spalten → Vollupdate.
    func upsertFromCache(_ cached: [CachedAsset]) {
        guard !cached.isEmpty else { return }
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = """
                INSERT INTO grid_assets
                (id, type, fileCreatedAt, isFavorite, isArchived, isTrashed, isHidden,
                 duration, thumbhash, width, height, originalFileName, fileModifiedAt, lensModel, cameraModel,
                 city, country, livePhotoVideoId, latitude, longitude, cameraMake, fileSizeInByte)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    type             = excluded.type,
                    fileCreatedAt    = excluded.fileCreatedAt,
                    isFavorite       = excluded.isFavorite,
                    isArchived       = excluded.isArchived,
                    isTrashed        = excluded.isTrashed,
                    isHidden         = excluded.isHidden,
                    duration         = excluded.duration,
                    thumbhash        = excluded.thumbhash,
                    width            = excluded.width,
                    height           = excluded.height,
                    originalFileName = excluded.originalFileName,
                    fileModifiedAt   = excluded.fileModifiedAt,
                    lensModel        = excluded.lensModel,
                    cameraModel      = excluded.cameraModel,
                    city             = excluded.city,
                    country          = excluded.country,
                    livePhotoVideoId = excluded.livePhotoVideoId,
                    latitude         = excluded.latitude,
                    longitude        = excluded.longitude,
                    cameraMake       = excluded.cameraMake,
                    fileSizeInByte   = excluded.fileSizeInByte
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for asset in cached {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                bindText(stmt, 1, asset.assetId)
                bindText(stmt, 2, asset.type)
                bindText(stmt, 3, asset.fileCreatedAt)
                sqlite3_bind_int(stmt, 4, asset.isFavorite ? 1 : 0)
                sqlite3_bind_int(stmt, 5, asset.isArchived ? 1 : 0)
                sqlite3_bind_int(stmt, 6, asset.isTrashed ? 1 : 0)
                sqlite3_bind_int(stmt, 7, asset.isHidden ? 1 : 0)
                bindOptionalText(stmt, 8, asset.duration)
                bindOptionalText(stmt, 9, asset.thumbhash)
                bindOptionalInt(stmt, 10, asset.width)
                bindOptionalInt(stmt, 11, asset.height)
                bindText(stmt, 12, asset.originalFileName)
                bindText(stmt, 13, asset.fileModifiedAt)
                bindOptionalText(stmt, 14, asset.lensModel)
                bindOptionalText(stmt, 15, asset.cameraModel)
                bindOptionalText(stmt, 16, asset.city)
                bindOptionalText(stmt, 17, asset.country)
                bindOptionalText(stmt, 18, asset.livePhotoVideoId)
                bindOptionalDouble(stmt, 19, asset.latitude)
                bindOptionalDouble(stmt, 20, asset.longitude)
                bindOptionalText(stmt, 21, asset.cameraMake)
                bindOptionalInt(stmt, 22, asset.fileSizeInByte)

                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Batch upsert from SyncAsset objects (used during stream sync).
    /// Quelle: `SyncAssetV1`. Trägt weder Bildmaße noch EXIF → width, height, lensModel,
    /// cameraModel, city und country werden im UPDATE ausgelassen und behalten ihren
    /// Bestandswert. Vorher setzte INSERT OR REPLACE sie bei jedem Sync auf NULL.
    func upsertFromSync(_ syncAssets: [SyncAsset]) {
        guard !syncAssets.isEmpty else { return }
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            // fileCreatedAt/fileModifiedAt können im Stream fehlen und werden dann als ""
            // gebunden. COALESCE(NULLIF(...)) verhindert, dass ein leerer Wert ein
            // vorhandenes Datum überschreibt — das würde die Timeline-Sortierung zerstören.
            let sql = """
                INSERT INTO grid_assets
                (id, type, fileCreatedAt, isFavorite, isArchived, isTrashed, isHidden,
                 duration, thumbhash, width, height, originalFileName, fileModifiedAt, lensModel, cameraModel,
                 city, country, livePhotoVideoId, checksum, stackId)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    type             = excluded.type,
                    fileCreatedAt    = COALESCE(NULLIF(excluded.fileCreatedAt, ''), grid_assets.fileCreatedAt),
                    isFavorite       = excluded.isFavorite,
                    isArchived       = excluded.isArchived,
                    isTrashed        = excluded.isTrashed,
                    isHidden         = excluded.isHidden,
                    duration         = excluded.duration,
                    thumbhash        = excluded.thumbhash,
                    originalFileName = excluded.originalFileName,
                    fileModifiedAt   = COALESCE(NULLIF(excluded.fileModifiedAt, ''), grid_assets.fileModifiedAt),
                    livePhotoVideoId = excluded.livePhotoVideoId,
                    checksum         = excluded.checksum,
                    stackId          = COALESCE(excluded.stackId, grid_assets.stackId)
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            // Gesperrte Assets werden nie lokal gespeichert – sie sind nur live
            // abrufbar. Ein Asset kann aber erst nachträglich in den gesperrten
            // Ordner wandern: dann liegt es schon im Index und muss raus, sonst
            // bleibt es in der Timeline stehen.
            var lockedIds: [String] = []

            for asset in syncAssets {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                let isArchived = asset.visibility == "archive"
                let isHidden = asset.visibility == "hidden"
                let isTrashed = asset.deletedAt != nil

                if asset.visibility == "locked" {
                    lockedIds.append(asset.id)
                    continue
                }

                bindText(stmt, 1, asset.id)
                bindText(stmt, 2, asset.type)
                bindText(stmt, 3, asset.fileCreatedAt ?? "")
                sqlite3_bind_int(stmt, 4, asset.isFavorite ? 1 : 0)
                sqlite3_bind_int(stmt, 5, isArchived ? 1 : 0)
                sqlite3_bind_int(stmt, 6, isTrashed ? 1 : 0)
                sqlite3_bind_int(stmt, 7, isHidden ? 1 : 0)
                bindOptionalText(stmt, 8, asset.duration)
                bindOptionalText(stmt, 9, asset.thumbhash)
                // Die folgenden NULL-Bindungen wirken nur noch im INSERT-Zweig, also für
                // Assets, die der Index noch nicht kennt. Beim UPDATE bleiben die
                // Bestandswerte stehen, weil diese Spalten im DO UPDATE SET fehlen.
                sqlite3_bind_null(stmt, 10)  // width not in SyncAsset
                sqlite3_bind_null(stmt, 11)  // height not in SyncAsset
                bindText(stmt, 12, asset.originalFileName)
                let createdAt = asset.fileCreatedAt ?? ""
                bindText(stmt, 13, asset.fileModifiedAt ?? createdAt)
                sqlite3_bind_null(stmt, 14)  // lensModel not in SyncAssetV1
                sqlite3_bind_null(stmt, 15)  // cameraModel not in SyncAssetV1
                sqlite3_bind_null(stmt, 16)  // city not in SyncAssetV1
                sqlite3_bind_null(stmt, 17)  // country not in SyncAssetV1
                bindOptionalText(stmt, 18, asset.livePhotoVideoId)
                bindText(stmt, 19, asset.checksum)
                bindOptionalText(stmt, 20, asset.stackId)

                sqlite3_step(stmt)
            }

            // Gesperrte Assets aus dem Index entfernen — in derselben Transaktion,
            // `delete(ids:)` würde writeQueue.sync erneut betreten.
            if !lockedIds.isEmpty {
                var deleteStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM grid_assets WHERE id = ?", -1, &deleteStmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(deleteStmt) }
                    for id in lockedIds {
                        sqlite3_reset(deleteStmt)
                        bindText(deleteStmt, 1, id)
                        sqlite3_step(deleteStmt)
                    }
                }
            }

            exec("COMMIT")
        }
    }

    /// EXIF-Spalten aus dem Sync-Stream (`SyncAssetExif`) nachtragen — und die Zeile
    /// als EXIF-geprüft markieren: Eine Stream-Zeile ist die autoritative Antwort
    /// des Servers, genau das, was `exifCheckedAt` bedeutet („wir haben gefragt").
    ///
    /// Bewusst UPDATE statt Upsert: Die Asset-Zeile legt `upsertFromSync` an.
    /// Fehlt sie, ist das Asset lokal absichtlich nicht vorhanden (gesperrt) —
    /// dann läuft das UPDATE ins Leere. Die Nachzügler-Behandlung (EXIF kam vor
    /// seinem Asset) macht die SyncEngine über den SwiftData-Abgleich, nicht SQLite.
    ///
    /// **Maße:** Der Stream liefert die **rohen Sensormaße**. Am 06.09.2026 über 154.966
    /// Stream-Zeilen ausgezählt: Bei `orientation = 6` kamen 33.357-mal quere Maße und
    /// kein einziges hohes — obwohl das genau die hochkant fotografierten Bilder sind.
    /// ``ExifOrientation`` macht daraus die Anzeigegröße.
    ///
    /// **Überschrieben wird nur, wenn die Orientierung tatsächlich tauscht** (5–8).
    /// Diese Einschränkung ist teuer gelernt: Ein erster Anlauf ließ jede EXIF-Zeile die
    /// Maße überschreiben und ersetzte damit auch die guten Top-Level-Werte aus der
    /// REST-API durch rohe Sensormaße — die Zahl der Hochformate fiel von 71.647 auf
    /// 37.653. Wo getauscht wird, ist das Ergebnis dagegen dieselbe Anzeigegröße, die
    /// auch die REST-API meldet; dort kann das Überschreiben nichts kaputt machen.
    ///
    /// Ohne Tausch bleibt es beim alten Verhalten: nur auffüllen, nichts überschreiben.
    ///
    /// `exifOrientation` wird mitgeschrieben — nicht, weil es beim Lesen gebraucht würde
    /// (die Maße sind ja bereits korrigiert), sondern als Beleg, dass diese Zeile die
    /// Korrektur gesehen hat. Genau daran erkennt `orientationColumnComplete()`, ob der
    /// einmalige Nachlauf noch aussteht. `0` heißt „der Server führt für dieses Asset
    /// keine Orientierung", `NULL` heißt „noch nicht nachgezogen".
    func updateExifFromSync(_ exifs: [SyncAssetExif]) {
        guard !exifs.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())

        writeQueue.sync {
            guard let db else { return }
            exec("BEGIN TRANSACTION")

            let sql = """
                UPDATE grid_assets SET
                    city           = ?,
                    country        = ?,
                    latitude       = ?,
                    longitude      = ?,
                    cameraMake     = ?,
                    cameraModel    = ?,
                    lensModel      = ?,
                    fileSizeInByte = ?,
                    width          = CASE WHEN ?14 = 1 THEN ?9  ELSE COALESCE(width, ?9)   END,
                    height         = CASE WHEN ?14 = 1 THEN ?10 ELSE COALESCE(height, ?10) END,
                    exifOrientation = ?11,
                    exifCheckedAt  = ?12,
                    rating         = ?15
                WHERE id = ?13
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for exif in exifs {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindOptionalText(stmt, 1, exif.city)
                bindOptionalText(stmt, 2, exif.country)
                bindOptionalDouble(stmt, 3, exif.latitude)
                bindOptionalDouble(stmt, 4, exif.longitude)
                bindOptionalText(stmt, 5, exif.make)
                bindOptionalText(stmt, 6, exif.model)
                bindOptionalText(stmt, 7, exif.lensModel)
                bindOptionalInt(stmt, 8, exif.fileSizeInByte)
                let tauscht = ExifOrientation.swapsSides(exif.orientation)
                let masse = ExifOrientation.displaySize(
                    width: exif.exifImageWidth ?? 0,
                    height: exif.exifImageHeight ?? 0,
                    orientation: exif.orientation
                )
                let hatMasse = exif.exifImageWidth != nil && exif.exifImageHeight != nil
                bindOptionalInt(stmt, 9, hatMasse ? masse.width : nil)
                bindOptionalInt(stmt, 10, hatMasse ? masse.height : nil)
                // 0 statt NULL, wenn der Server nichts führt: NULL bleibt der Marke
                // „noch nicht nachgezogen" vorbehalten.
                sqlite3_bind_int(stmt, 11, Int32(exif.orientation ?? 0))
                bindText(stmt, 12, stamp)
                bindText(stmt, 13, exif.assetId)
                // Überschreiben nur, wenn die Orientierung tatsächlich etwas ändert —
                // siehe die lange Begründung über dieser Funktion.
                sqlite3_bind_int(stmt, 14, (tauscht && hatMasse) ? 1 : 0)
                bindOptionalInt(stmt, 15, RatingShortcut.normalizedRating(exif.rating ?? 0))
                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Load ALL visible assets that match a given camera model (case-insensitive LIKE).
    /// Used for Smart Album deep scans — bypasses the 4 000-asset window.
    func loadVisible(matchingCameraModel model: String) -> [Asset] {
        var result: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                  AND cameraModel LIKE ? ESCAPE '\\'
                ORDER BY fileCreatedAt DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, "%\(model)%")
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(assetFromRow(stmt))
            }
        }
        return result
    }

    /// Modell, EXIF-Vermerk und Aufnahmezeit je ID — für „Nach Kamera aufteilen".
    ///
    /// IDs, die der Index nicht kennt, kommen als „EXIF unbekannt" ohne Aufnahmezeit
    /// zurück, statt still zu fehlen: Sonst schrumpfte die Auswahl beim Übernehmen um
    /// Fotos, die der Nutzer nie abgewählt hat. Die Reihenfolge ist die der Eingabe.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist.
    func kameraZeilen(ids: [String]) -> [KameraZeile]? {
        guard !ids.isEmpty else { return [] }
        var gefunden: [String: KameraZeile] = [:]
        var readable = true

        readQueue.sync {
            guard let db = readDB else { readable = false; return }
            Self.forEachChunk(of: ids) { chunk in
                guard readable else { return }
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = """
                    SELECT id, NULLIF(TRIM(cameraModel), ''), exifCheckedAt IS NOT NULL,
                           CAST(strftime('%s', fileCreatedAt) AS INTEGER)
                    FROM grid_assets
                    WHERE id IN (\(placeholders))
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    readable = false
                    return
                }
                defer { sqlite3_finalize(stmt) }
                for (i, id) in chunk.enumerated() {
                    bindText(stmt, Int32(i + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let zeile = KameraZeile(
                        id: columnText(stmt, 0),
                        modell: columnOptionalText(stmt, 1),
                        exifGeprueft: sqlite3_column_int(stmt, 2) != 0,
                        aufnahme: columnOptionalInt(stmt, 3)
                    )
                    gefunden[zeile.id] = zeile
                }
            }
        }

        guard readable else {
            AppLogger.app.error("kameraZeilen: Grid-Index nicht lesbar")
            return nil
        }
        return ids.map {
            gefunden[$0] ?? KameraZeile(id: $0, modell: nil, exifGeprueft: false, aufnahme: nil)
        }
    }

    /// Sichtbare Fotos je Kameramodell in einem Zeitfenster (Sekunden seit 1970) —
    /// daraus bestimmt „Nach Kamera aufteilen" die Hauptkamera des Zeitraums.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist.
    func kameraAnzahlen(in fenster: ClosedRange<Int>) -> [String: Int]? {
        var result: [String: Int] = [:]
        var readable = true

        readQueue.sync {
            guard let db = readDB else { readable = false; return }
            let sql = """
                SELECT TRIM(cameraModel), COUNT(*)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                  AND cameraModel IS NOT NULL AND TRIM(cameraModel) <> ''
                  AND CAST(strftime('%s', fileCreatedAt) AS INTEGER) BETWEEN ? AND ?
                GROUP BY TRIM(cameraModel)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                readable = false
                return
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(fenster.lowerBound))
            sqlite3_bind_int64(stmt, 2, Int64(fenster.upperBound))
            while sqlite3_step(stmt) == SQLITE_ROW {
                result[columnText(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
            }
        }

        guard readable else {
            AppLogger.app.error("kameraAnzahlen: Grid-Index nicht lesbar")
            return nil
        }
        return result
    }

    /// Alle sichtbaren Assets im Umkreis einer Koordinate.
    ///
    /// Zweistufig, weil SQLite keine Entfernungsfunktion hat: Erst schneidet ein
    /// Rechteck den Kandidatenkreis grob heraus — das kann über `latitude`/`longitude`
    /// laufen —, dann rechnet ``GeoDistance/meters(fromLat:fromLon:toLat:toLon:)`` die
    /// echte Entfernung nach. Ohne den zweiten Schritt wären die Ecken des Rechtecks
    /// bis zu 41 % zu weit entfernt.
    ///
    /// Das ist die Grundlage der Straßensuche: Immich kennt pro Foto nur Stadt, Land
    /// und Bundesland, aber die Koordinaten stehen hier.
    func loadVisible(nearLatitude lat: Double, longitude lon: Double, radiusMeters radius: Double) -> [Asset] {
        let box = GeoDistance.boundingBox(lat: lat, lon: lon, radius: radius)
        var result: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                  AND latitude IS NOT NULL AND longitude IS NOT NULL
                  AND latitude BETWEEN ? AND ?
                  AND longitude BETWEEN ? AND ?
                ORDER BY fileCreatedAt DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, box.minLat)
            sqlite3_bind_double(stmt, 2, box.maxLat)
            sqlite3_bind_double(stmt, 3, box.minLon)
            sqlite3_bind_double(stmt, 4, box.maxLon)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let asset = assetFromRow(stmt)
                guard let aLat = asset.exifInfo?.latitude, let aLon = asset.exifInfo?.longitude else { continue }
                if GeoDistance.meters(fromLat: lat, fromLon: lon, toLat: aLat, toLon: aLon) <= radius {
                    result.append(asset)
                }
            }
        }
        return result
    }

    /// Return all distinct, non-null camera models in the index, sorted alphabetically.
    /// Used to populate the Smart Album camera-rule picker.
    /// Count of non-trashed assets that have no cameraModel AND no city (= EXIF never loaded).
    /// Von den übergebenen IDs diejenigen, die noch nie beim Server nach EXIF gefragt
    /// wurden.
    ///
    /// `exifCheckedAt` bedeutet **nicht** „hat EXIF", sondern „wir haben danach gefragt".
    /// Ein Scan, ein Screenshot oder ein WhatsApp-Bild wird einmal gefragt, kommt leer
    /// zurück, wird markiert — und taucht nie wieder auf. Eine Abfrage auf das *Ergebnis*
    /// (`cameraModel IS NULL`) könnte das nicht und würde solche Assets bei jedem
    /// Durchlauf erneut anfragen.
    ///
    /// Wird nach jedem Sync nur für die *geänderten* Assets aufgerufen, ist also so groß
    /// wie der Sync und nicht wie die Bibliothek.
    ///
    /// Bewusst **ohne** das `isHidden = 0` der Zählfunktionen: Die Pools der Aufrufer
    /// (Grid, Person-Fetch, Deep-Scan, Server-Suche) enthalten nie versteckte Assets.
    /// Käme doch eine versteckte ID herein, ist „ungeprüft" die sichere Antwort — das
    /// EXIF-Gate der Smart Albums hält sie dann konservativ zurück, statt sie mit
    /// leeren EXIF-Spalten als „hat kein GPS" in einen Server-Mirror hochzuladen.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist — sei es, weil die
    ///   Lese-Verbindung nie erfolgreich geöffnet wurde, sei es, weil ein Statement
    ///   nicht vorbereitet werden konnte. Ein leeres Array bedeutet dagegen „nichts
    ///   offen". Der Aufrufer muss beides unterscheiden können: diese Liste füttert
    ///   das EXIF-Gate der Smart Albums — ein fälschliches `[]` ließe dort jedes Asset
    ///   als EXIF-geprüft gelten, obwohl niemand nachgesehen hat.
    func idsMissingExifCheck(among ids: [String]) -> [String]? {
        guard !ids.isEmpty else { return [] }
        var result: [String] = []
        var readable = true

        readQueue.sync {
            guard let db = readDB else {
                AppLogger.app.error("idsMissingExifCheck: Grid-Index nicht lesbar — Lese-Verbindung nicht offen")
                readable = false
                return
            }

            Self.forEachChunk(of: ids) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = """
                    SELECT id FROM grid_assets
                    WHERE id IN (\(placeholders))
                      AND exifCheckedAt IS NULL
                """

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    AppLogger.app.error("idsMissingExifCheck: Statement konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                    readable = false
                    return
                }
                defer { sqlite3_finalize(stmt) }

                for (index, id) in chunk.enumerated() {
                    bindText(stmt, Int32(index + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let raw = sqlite3_column_text(stmt, 0) {
                        result.append(String(cString: raw))
                    }
                }
            }
        }
        return readable ? result : nil
    }

    /// Der ehrliche Nenner für die EXIF-Reparatur: wie viele Assets wurden noch nie
    /// beim Server nach EXIF gefragt.
    ///
    /// Die frühere Zählung fragte nach dem *Ergebnis* („kein cameraModel, keine city")
    /// und zählte damit auch Scans, Screenshots und Messenger-Bilder mit, die nie EXIF
    /// hatten und nie welches bekommen können. Der Fortschrittsbalken blieb deshalb
    /// stehen und sprang am Ende ohne Erklärung auf „fertig".
    /// Offene EXIF-Prüfungen, oder `0`, wenn die Abfrage nicht durchlief.
    ///
    /// Für Anzeigezwecke reicht das. Wer daraus ableitet, dass **nichts zu tun** ist,
    /// nimmt ``countAssetsWithoutExifCheckChecked()`` — sonst sieht ein Lesefehler
    /// aus wie „alles geprüft".
    /// Ab welcher Indexgröße der Größenvergleich mit SwiftData überhaupt etwas aussagt.
    ///
    /// Unterhalb davon sind Schwankungen normal (frische Installation, laufender
    /// Erstsync) und ein Vergleich hieße nichts.
    static let storeComparisonMinimumRows = 500

    /// Ob der SwiftData-Bestand **deutlich** kleiner ist als der Grid-Index — das
    /// Kennzeichen eines zurückgesetzten Stores neben einem überlebenden Index.
    ///
    /// Diese Rechnung stand an zwei Stellen mit denselben Zahlen: hier im
    /// EXIF-v8-Backfill und in `SyncEngine.performSync`. Der Kommentar am Backfill
    /// verlangte ausdrücklich, dass „beide Stellen dieselbe Vorstellung von ‚deutlich
    /// weniger'" haben — durchgesetzt war das nicht.
    ///
    /// Bewusst **ohne** `Int?`: Was ein Lesefehler bedeutet, ist an den beiden Stellen
    /// verschieden. Hier heißt eine unlesbare Zählung „abbrechen" (sicher), im
    /// `SyncEngine` müsste sie „nichts tun" heißen, weil ein Ja dort einen
    /// Komplett-Neuabgleich auslöst. Gemeinsam ist der Schwellenwert, nicht die
    /// Deutung des Fehlers.
    static func swiftDataLooksSmaller(cachedCount: Int, gridCount: Int) -> Bool {
        gridCount > storeComparisonMinimumRows && cachedCount < gridCount / 2
    }

    func countAssetsWithoutExifCheck() -> Int {
        countAssetsWithoutExifCheckChecked() ?? 0
    }

    /// Wie ``countAssetsWithoutExifCheck()``, aber `nil`, wenn die Abfrage nicht
    /// durchlief. Dieselbe Unterscheidung wie bei ``countVisibleChecked()``.
    func countAssetsWithoutExifCheckChecked() -> Int? {
        var result: Int?
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            // `isHidden = 0`: Versteckte Assets (Motion-Photo-Videoteile) bekommen vom
            // Server nie EXIF und fehlen in der Server-Suche — die Reparatur kann sie
            // nie als geprüft markieren. Im Nenner hielten sie die Anzeige dauerhaft
            // auf „n noch nicht geprüft".
            let sql = "SELECT COUNT(*) FROM grid_assets WHERE isTrashed = 0 AND isHidden = 0 AND exifCheckedAt IS NULL"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                result = Int(sqlite3_column_int(stmt, 0))
            }
        }
        return result
    }

    /// Vermerkt für die übergebenen IDs, dass der Server nach EXIF gefragt wurde —
    /// unabhängig davon, ob er welches geliefert hat.
    func markExifChecked(ids: [String], at date: Date = Date()) {
        guard !ids.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: date)

        writeQueue.sync {
            guard let db else { return }
            exec("BEGIN TRANSACTION")

            var offset = 0
            while offset < ids.count {
                let chunk = Array(ids[offset..<min(offset + 900, ids.count)])
                offset += chunk.count

                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "UPDATE grid_assets SET exifCheckedAt = ? WHERE id IN (\(placeholders))"

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
                defer { sqlite3_finalize(stmt) }

                bindText(stmt, 1, stamp)
                for (index, id) in chunk.enumerated() {
                    bindText(stmt, Int32(index + 2), id)
                }
                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Marke für den einmaligen Checksum-Backfill nach der v9-Migration.
    /// UserDefaults statt SwiftData aus demselben Grund wie `exifV8BackfillKey`:
    /// eine Schema-Migration wäre für eine Fortschrittsmarke der falsche Preis.
    /// Gelöscht wird sie erst, wenn der Checkpoint-Reset-Replay durchgelaufen
    /// ist (SyncEngine) — bis dahin wiederholt jeder Sync den Versuch.
    static let checksumBackfillPendingKey = "gridIndex.checksumBackfillPending"

    func isChecksumBackfillPending() -> Bool {
        defaults.bool(forKey: Self.checksumBackfillPendingKey)
    }

    func clearChecksumBackfillPending() {
        defaults.removeObject(forKey: Self.checksumBackfillPendingKey)
        defaults.removeObject(forKey: Self.checksumBackfillAttemptsKey)
    }

    /// Ob die checksum-Spalte nachweislich vollständig ist.
    ///
    /// Drei Antworten, bewusst getrennt:
    /// - `true`:  Tabelle hat Zeilen und keine ohne Checksum — Backfill unnötig,
    ///            die Marke darf fallen.
    /// - `false`: Es fehlen Checksums ODER die Tabelle ist leer. Leer heißt nicht
    ///            vollständig: Ein laufender Neuaufbau aus SwiftData
    ///            (`upsertFromCache`, ohne Checksum) füllt sie gleich mit
    ///            NULL-Checksums — die Marke muss stehen bleiben.
    /// - `nil`:   Index nicht lesbar. Weder Marke fällen noch Replay anstoßen —
    ///            der nächste Sync fragt erneut.
    func checksumColumnComplete() -> Bool? {
        var result: Bool?
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            let sql = """
                SELECT EXISTS(SELECT 1 FROM grid_assets),
                       EXISTS(SELECT 1 FROM grid_assets WHERE checksum IS NULL)
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                let hasRows = sqlite3_column_int(stmt, 0) != 0
                let hasNulls = sqlite3_column_int(stmt, 1) != 0
                result = hasRows && !hasNulls
            }
        }
        return result
    }
}
