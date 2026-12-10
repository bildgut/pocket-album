import Foundation
import SQLite3

extension GridIndexStore {

    // MARK: - Duplikatsuche

    /// Die Projektion der Duplikatsuche.
    ///
    /// Bewusst **kein** `ORDER BY`: Der Matcher sortiert ohnehin nach `(Zeit, ID)`,
    /// und ein `ORDER BY fileCreatedAt` über 155 000 Zeilen zwingt SQLite entweder
    /// zu einem eigenen Sortierschritt oder auf einen Index, der die übrigen
    /// Spalten nicht abdeckt. In Swift über `Int`-Zeitstempel zu sortieren ist
    /// billiger.
    ///
    /// Bewusst auch **kein** eigener partieller Index, anders als beim Geo-Scan:
    /// Dort deckte ein schmaler Index vier Spalten ab, hier werden fast alle
    /// gebraucht — ein deckender Index wäre eine zweite Kopie der Tabelle. Der
    /// gefilterte Tabellenscan ist für diese Abfrage der richtige Zugriff.
    ///
    /// `NOT INDEXED` ist deshalb kein Zierrat, sondern nötig: Nachgemessen wählt
    /// SQLite sonst `idx_grid_geo_scan`, weil dessen Prädikat von dieser
    /// `WHERE`-Bedingung impliziert wird. Das Ergebnis bliebe richtig, aber der
    /// Index deckt nur sieben der siebzehn Spalten ab — für alle übrigen fiele je
    /// Zeile ein Sprung in die Tabelle an, 155 000 Mal in zufälliger Reihenfolge.
    ///
    /// `exifCheckedAt IS NOT NULL` ist dieselbe tragende Bedingung wie beim
    /// Geo-Scan: Ohne sie kämen Assets in die Auswertung, nach deren EXIF nie
    /// gefragt wurde. Deren `fileSizeInByte`, `width` und `height` sind per
    /// Definition `NULL` — die Identitätsregel und die Keeper-Wahl liefen damit ins
    /// Leere, und zwar lautlos.
    private static let dupeScanSQL = """
        SELECT id, type, originalFileName, CAST(strftime('%s', fileCreatedAt) AS INTEGER),
               fileSizeInByte, width, height, thumbhash, duration, isFavorite,
               latitude, longitude, cameraMake, cameraModel, lensModel, city, country, checksum,
               stackId
        FROM grid_assets NOT INDEXED
        WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND exifCheckedAt IS NOT NULL
    """

    /// Wie viele der EXIF-Felder im Index belegt sind, die die Keeper-Wahl kennt.
    private static let dupeExifFieldCount = 8.0

    /// Lädt die Zeilen der Duplikatsuche.
    ///
    /// Der Thumbhash wird hier **einmal** aus Base64 dekodiert, nicht bei jedem
    /// Vergleich: Über 155 000 Zeilen entstehen im Matcher Millionen Vergleiche,
    /// und jeder würde denselben String erneut auspacken.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist. Ein leeres `rows` heißt
    ///   dagegen „nichts Sichtbares" — zwei verschiedene Dinge, wie bei
    ///   `loadGeoScanRows`.
    func loadDupeScanRows() -> DupeIndexSnapshot? {
        var snapshot: DupeIndexSnapshot?

        readQueue.sync {
            guard let db = readDB else { return }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, Self.dupeScanSQL, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("Duplikatsuche: Abfrage konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            defer { sqlite3_finalize(stmt) }

            var rows: [DupeScanRow] = []
            rows.reserveCapacity(100_000)
            var unparsable = 0
            var withoutThumbhash = 0
            var withoutSize = 0

            while sqlite3_step(stmt) == SQLITE_ROW {
                // Unlesbare Zeitstempel werden gezählt, nicht in SQL weggefiltert —
                // sonst fehlten sie später kommentarlos in jeder Bilanz.
                guard sqlite3_column_type(stmt, 3) != SQLITE_NULL else {
                    unparsable += 1
                    continue
                }

                let hashBytes = Self.decodeThumbhash(columnOptionalText(stmt, 7))
                if hashBytes == nil { withoutThumbhash += 1 }

                let size = columnOptionalInt(stmt, 4)
                let width = columnOptionalInt(stmt, 5)
                let height = columnOptionalInt(stmt, 6)
                if size == nil || width == nil || height == nil { withoutSize += 1 }

                let latitude = columnOptionalDouble(stmt, 10)
                let longitude = columnOptionalDouble(stmt, 11)

                var filled = 0.0
                if size != nil { filled += 1 }
                if width != nil { filled += 1 }
                if height != nil { filled += 1 }
                if latitude != nil, longitude != nil { filled += 1 }
                if columnOptionalText(stmt, 12) != nil { filled += 1 }   // cameraMake
                if columnOptionalText(stmt, 13) != nil { filled += 1 }   // cameraModel
                if columnOptionalText(stmt, 14) != nil { filled += 1 }   // lensModel
                if columnOptionalText(stmt, 15) != nil { filled += 1 }   // city

                rows.append(DupeScanRow(
                    id: columnText(stmt, 0),
                    type: AssetType(rawValue: columnText(stmt, 1)) ?? .image,
                    timestamp: Int(sqlite3_column_int64(stmt, 3)),
                    fileName: columnText(stmt, 2),
                    fileSize: size,
                    width: width,
                    height: height,
                    thumbhash: hashBytes,
                    durationMs: Self.durationMilliseconds(columnOptionalText(stmt, 8)),
                    isFavorite: sqlite3_column_int(stmt, 9) != 0,
                    hasCoordinates: latitude != nil && longitude != nil,
                    exifCompleteness: filled / Self.dupeExifFieldCount,
                    checksum: columnOptionalText(stmt, 17),
                    stackId: columnOptionalText(stmt, 18)
                ))
            }

            snapshot = DupeIndexSnapshot(
                rows: rows,
                rowsWithoutThumbhash: withoutThumbhash,
                rowsWithoutSize: withoutSize,
                unparsableTimestampCount: unparsable
            )
        }

        return snapshot
    }

    /// Der Abfrageplan der Duplikatsuche.
    ///
    /// Bewusst `internal`, aus demselben Grund wie `geoScanQueryPlan`: Die Tests
    /// weisen damit nach, dass die Abfrage tatsächlich über den gefilterten
    /// Tabellenscan läuft und nicht versehentlich auf einen unpassenden Index
    /// fällt, der Zeilen ausließe.
    func dupeScanQueryPlan() -> [String] {
        var plan: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(Self.dupeScanSQL)", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                plan.append(columnText(stmt, 3))
            }
        }
        return plan
    }

    /// Base64 → Bytes. `nil`, sobald der Wert fehlt oder sich nicht lesen lässt —
    /// für solche Zeilen greifen im Matcher nur die exakten Regeln.
    static func decodeThumbhash(_ base64: String?) -> [UInt8]? {
        guard let base64, !base64.isEmpty,
              let data = Data(base64Encoded: base64), !data.isEmpty
        else { return nil }
        return [UInt8](data)
    }

    /// `"HH:MM:SS.mmm"` → Millisekunden. Immich liefert die Laufzeit als Text.
    static func durationMilliseconds(_ text: String?) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        let parts = text.split(separator: ":")
        guard parts.count == 3,
              let hours = Int(parts[0]),
              let minutes = Int(parts[1]),
              let seconds = Double(parts[2]),
              // `Double("nan")`, `Double("inf")` und `Double("1e30")` parsen
              // alle erfolgreich, die Umwandlung nach `Int` unten bricht auf
              // ihnen mit SIGTRAP ab.
              seconds.isFinite, seconds >= 0, hours >= 0, minutes >= 0
        else { return nil }
        let milliseconds = (Double(hours) * 3600 + Double(minutes) * 60 + seconds) * 1000
        // Auch die Stundenstelle kann überlaufen: `Int(parts[0])` nimmt
        // `Int.max` klaglos an, mal 3 600 000 liegt das weit jenseits von
        // `Int`. Hier steht bewusst keine inhaltliche Obergrenze wie die
        // 86 400 s auf der Sekundenstelle — dieser Wert wandert in den Index,
        // nicht auf den Bildschirm, und soll nicht beschnitten werden.
        guard milliseconds < Double(Int.max) else { return nil }
        return Int(milliseconds.rounded())
    }

    /// Setzt oder löscht die Koordinaten der übergebenen Assets.
    ///
    /// Bewusst **ohne** den `latitude IS NULL`-Schutz aus `writeExifV8`: Dieser Schreibvorgang
    /// spiegelt eine bereits erfolgreiche Server-Antwort, ist also autoritativ — und das
    /// Rückgängigmachen muss die eben gesetzten Werte überschreiben können.
    ///
    /// Rührt `exifCheckedAt` nicht an: Der Prüfvermerk ist eine Aussage darüber, ob der
    /// Server gefragt wurde, nicht darüber, was in den Spalten steht.
    ///
    /// - Returns: `false`, sobald ein Schritt fehlschlägt — der Aufrufer soll das
    ///   protokollieren statt Erfolg anzunehmen.
    @discardableResult
    func updateLocation(ids: [String], latitude: Double?, longitude: Double?) -> Bool {
        guard !ids.isEmpty else { return true }

        var success = false
        writeQueue.sync {
            guard let db else { return }
            guard exec("BEGIN TRANSACTION") == SQLITE_OK else {
                AppLogger.app.error("GPS-Schreiben: BEGIN fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                return
            }

            var offset = 0
            while offset < ids.count {
                let chunk = Array(ids[offset..<min(offset + 900, ids.count)])
                offset += chunk.count

                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "UPDATE grid_assets SET latitude = ?, longitude = ? WHERE id IN (\(placeholders))"

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    AppLogger.app.error("GPS-Schreiben: UPDATE konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                    exec("ROLLBACK")
                    return
                }
                defer { sqlite3_finalize(stmt) }

                bindOptionalDouble(stmt, 1, latitude)
                bindOptionalDouble(stmt, 2, longitude)
                for (index, id) in chunk.enumerated() {
                    bindText(stmt, Int32(index + 3), id)
                }

                let stepResult = sqlite3_step(stmt)
                guard stepResult == SQLITE_DONE else {
                    AppLogger.app.error("GPS-Schreiben: UPDATE-step fehlgeschlagen (code=\(stepResult)): \(String(cString: sqlite3_errmsg(db)))")
                    exec("ROLLBACK")
                    return
                }
            }

            guard exec("COMMIT") == SQLITE_OK else {
                AppLogger.app.error("GPS-Schreiben: COMMIT fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                exec("ROLLBACK")
                return
            }
            success = true
        }
        return success
    }

    /// Wie `updateLocation(ids:latitude:longitude:)`, aber mit **eigener** Koordinate je
    /// Asset — der Paar-Modus interpoliert für jede Waise einen anderen Punkt.
    ///
    /// Alles in einer Transaktion: bei mehreren hundert Vorschlägen wären Einzelaufrufe
    /// ebenso viele `BEGIN`/`COMMIT`-Paare.
    @discardableResult
    func updateLocations(_ entries: [(id: String, latitude: Double?, longitude: Double?)]) -> Bool {
        guard !entries.isEmpty else { return true }

        var success = false
        writeQueue.sync {
            guard let db else { return }
            guard exec("BEGIN TRANSACTION") == SQLITE_OK else {
                AppLogger.app.error("GPS-Schreiben: BEGIN fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                return
            }

            let sql = "UPDATE grid_assets SET latitude = ?, longitude = ? WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("GPS-Schreiben: UPDATE konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for entry in entries {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindOptionalDouble(stmt, 1, entry.latitude)
                bindOptionalDouble(stmt, 2, entry.longitude)
                bindText(stmt, 3, entry.id)

                let stepResult = sqlite3_step(stmt)
                guard stepResult == SQLITE_DONE else {
                    AppLogger.app.error("GPS-Schreiben: UPDATE-step fehlgeschlagen (code=\(stepResult)): \(String(cString: sqlite3_errmsg(db)))")
                    exec("ROLLBACK")
                    return
                }
            }

            guard exec("COMMIT") == SQLITE_OK else {
                AppLogger.app.error("GPS-Schreiben: COMMIT fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                exec("ROLLBACK")
                return
            }
            success = true
        }
        return success
    }

    /// Load panorama assets directly from SQLite using aspect ratio filtering.
    /// Panoramas are defined as images with width/height >= 2.0.
    /// Much faster than a full SwiftData scan — no ORM overhead.
    /// Note: assets synced via SyncAsset (no EXIF) may have NULL width/height
    /// and won't appear here; they are caught by the SwiftData fallback.
    func loadPanoramas() -> [Asset] {
        var result: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }

            // A true panorama must pass the aspect-ratio test (≥2:1) AND at least one
            // "real camera" signal to weed out screenshots that happen to share the ratio:
            //
            //  • lensModel IS NOT NULL  → EXIF from a real camera lens (iPhone, DSLR, …)
            //  • width >= 4000          → raw resolution typical of stitched panoramas
            //
            // Additionally, filename patterns that are dead giveaways for screenshots are
            // excluded regardless of dimensions.
            //
            // Die Namen kommen aus `ScreenshotDetector.filenameMarkers` — hier stand eine
            // eigene Liste aus fünf Mustern, und der fehlte „bildschirmfoto". Auf einem
            // deutschen System heißen Bildschirmfotos genau so, und ein breites
            // (Ultrawide, 5K → über 4000 px) landete damit in „Panoramen".
            //
            // `screen-%` bleibt zusätzlich stehen: Das ist ein reines Präfixmuster ohne
            // Entsprechung im Detektor — dort würde ein unverankertes „screen-" auch
            // „Familie_am_Screen-Abend.jpg" treffen.
            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                  AND width IS NOT NULL AND height IS NOT NULL AND height > 0
                  AND (CAST(width AS REAL) / CAST(height AS REAL)) >= 2.0
                  AND (lensModel IS NOT NULL OR width >= 4000)
                  \(ScreenshotDetector.screenshotNameExclusionSQL)
                  AND originalFileName NOT LIKE 'screen-%' COLLATE NOCASE
                ORDER BY fileCreatedAt DESC
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            result.reserveCapacity(500)
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(assetFromRow(stmt))
            }
        }
        return result
    }
}
