import Foundation
import SQLite3
import os

/// Lightweight SQLite-backed grid index for fast cold-start asset loading.
///
/// Stores only the columns needed for the photo grid timeline (11 fields vs
/// SwiftData's 30+), enabling ~10× faster bulk reads on app launch.
///
/// Updated incrementally during sync — no separate rebuild step needed.
/// Falls back gracefully: if the grid index is empty (first launch), the
/// caller uses the existing SwiftData path instead.
final class GridIndexStore: Sendable {

    /// Shared instance using the default Application Support path
    /// (redirected to a temp directory when running under XCTest).
    static let shared: GridIndexStore = {
        let dbURL = AppEnvironment.supportDirectory.appending(path: "grid_index.sqlite")
        return GridIndexStore(path: dbURL.path, deferVacuum: true)
    }()

    private let dbPath: String
    /// Serialised queue for UI reads — high priority so scroll/load stays snappy.
    let readQueue  = DispatchQueue(label: "com.ralksta.immichmac.gridindex.read",  qos: .userInitiated)
    /// Serialised queue for bulk writes (sync upserts) — lower priority so large
    /// write batches don't starve reads. SQLite WAL mode allows concurrent readers
    /// even while a writer holds the lock, so using a separate queue at lower QoS
    /// ensures the OS schedules reads ahead of writes under contention.
    let writeQueue = DispatchQueue(label: "com.ralksta.immichmac.gridindex.write", qos: .utility)

    /// Dedicated write connection — only ever touched on writeQueue.
    /// Owns the schema and all mutations.
    private nonisolated(unsafe) var writeDB: OpaquePointer?

    /// Dedicated read connection — only ever touched on readQueue.
    /// Opened in read-only mode; WAL allows it to run concurrently with writes.
    nonisolated(unsafe) var readDB: OpaquePointer?

    // Convenience alias for write-side code (writeQueue only).
    var db: OpaquePointer? { writeDB }

    /// Wächter gegen doppelte Backfill-Läufe: Das `.task` an `ContentView` kann erneut
    /// feuern, wenn das Fenster geschlossen und über das Dock wieder geöffnet wird, bevor
    /// der erste Lauf durch ist und den Marker gesetzt hat — beide Läufe wären zwar
    /// idempotent, liefen aber minutenlang parallel über dieselben Queues. Ein einfaches
    /// `var` würde die `Sendable`-Konformität der Klasse verletzen; `OSAllocatedUnfairLock`
    /// macht das Lesen-und-Setzen atomar.
    let backfillInProgress = OSAllocatedUnfairLock(initialState: false)

    /// Ablage für die einmaligen Backfill-Marken (siehe `checksumBackfillPendingKey`,
    /// `exifV8BackfillKey`). Injizierbar, damit `GridIndexStoreTests` eine isolierte
    /// Suite übergeben können — der `Verbot: UserDefaults.standard`-Buildscript-Check
    /// (siehe `project.yml`) verbietet den direkten Zugriff auf `.standard` aus genau
    /// diesem Grund: Der app-gehostete Testlauf teilt sonst dieselbe Domain wie die
    /// ausgelieferte App.
    ///
    /// `nonisolated(unsafe)`: `UserDefaults` ist laut Apple threadsicher, im SDK aber
    /// nicht als `Sendable` markiert — die Eigenschaft wird nie neu zugewiesen.
    nonisolated(unsafe) let defaults: UserDefaults

    init(path: String, defaults: UserDefaults = AppEnvironment.defaults, deferVacuum: Bool = false) {
        self.dbPath = path
        self.defaults = defaults
        // Open + migrate on the write queue first so the schema exists before
        // any read connection is opened.
        writeQueue.sync { self.openWriteConnection(deferVacuum: deferVacuum) }
        readQueue.sync  { self.openReadConnection()  }
    }

    deinit {
        if let writeDB { sqlite3_close(writeDB) }
        if let readDB  { sqlite3_close(readDB)  }
    }

    // MARK: - Schema

    /// Opens the write connection and applies any pending schema migrations.
    /// Must only be called from writeQueue.
    private func openWriteConnection(deferVacuum: Bool) {
        guard sqlite3_open(dbPath, &writeDB) == SQLITE_OK else {
            AppLogger.app.error("GridIndexStore: failed to open write DB at \(self.dbPath)")
            return
        }
        migrateSchema()
        if deferVacuum {
            writeQueue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.vacuumIfFragmented()
            }
        } else {
            vacuumIfFragmented()
        }
    }

    /// Ab welchem Anteil leerer Seiten sich ein `VACUUM` lohnt. Nach vielen Resyncs
    /// waren 34 % der Datei (34 von 99 MB) leer — SQLite gibt gelöschte Seiten ohne
    /// `VACUUM` nicht an das Dateisystem zurück.
    static func sollteVacuum(pageCount: Int64, freelistCount: Int64) -> Bool {
        pageCount > 0 && freelistCount * 4 >= pageCount   // ≥ 25 %
    }

    /// Einmal beim Öffnen, noch vor der Leseverbindung — dauert bei 100 MB unter einer
    /// Sekunde und läuft nur, wenn wirklich viel leer steht.
    private func vacuumIfFragmented() {
        guard writeDB != nil else { return }
        func zahl(_ sql: String) -> Int64 {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(writeDB, sql, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return sqlite3_column_int64(stmt, 0)
        }
        let seiten = zahl("PRAGMA page_count")
        let frei = zahl("PRAGMA freelist_count")
        guard Self.sollteVacuum(pageCount: seiten, freelistCount: frei) else { return }
        execOn(writeDB, "VACUUM")
        AppLogger.app.info("GridIndexStore: VACUUM, \(frei) von \(seiten) Seiten waren leer")
    }

    /// Opens a read-only connection for the read queue.
    /// WAL mode lets this run concurrently with the write connection.
    /// Must only be called from readQueue.
    private func openReadConnection() {
        // SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX — no internal mutex needed
        // because we serialise all reads on readQueue ourselves.
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &readDB, flags, nil) == SQLITE_OK else {
            AppLogger.app.error("GridIndexStore: failed to open read DB at \(self.dbPath)")
            return
        }
        // Mirror performance settings on the read connection
        execOn(readDB, "PRAGMA cache_size = -16000")     // 16 MB read cache
        execOn(readDB, "PRAGMA mmap_size = 134217728")   // 128 MB Memory-Mapped I/O
        execOn(readDB, "PRAGMA temp_store = MEMORY")
    }

    private func migrateSchema() {
        // Performance tuning
        execOn(writeDB, "PRAGMA journal_mode = WAL")
        execOn(writeDB, "PRAGMA synchronous = NORMAL")
        execOn(writeDB, "PRAGMA cache_size = -8000")  // 8MB write-side cache

        // MARK: - Schema Versioning
        let currentVersion = 12
        let userVersion: Int32 = {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil)
            sqlite3_step(stmt)
            let v = sqlite3_column_int(stmt, 0)
            sqlite3_finalize(stmt)
            return v
        }()

        // Beide ALTER-Blöcke sind einzeln aufrufbar, damit ein Sprung von v6
        // direkt auf v8 nicht den Zwischenschritt überspringt.
        func addExifCheckedAtColumn() {
            exec("ALTER TABLE grid_assets ADD COLUMN exifCheckedAt TEXT")
            // Zeilen, die bereits EXIF tragen, gelten als geprüft — sie müssen nicht
            // noch einmal beim Server erfragt werden.
            exec("""
                UPDATE grid_assets SET exifCheckedAt = '1970-01-01T00:00:00Z'
                WHERE cameraModel IS NOT NULL OR lensModel IS NOT NULL
                   OR city IS NOT NULL OR country IS NOT NULL
            """)
        }

        func addExifV8Columns() {
            exec("ALTER TABLE grid_assets ADD COLUMN latitude REAL")
            exec("ALTER TABLE grid_assets ADD COLUMN longitude REAL")
            exec("ALTER TABLE grid_assets ADD COLUMN cameraMake TEXT")
            exec("ALTER TABLE grid_assets ADD COLUMN fileSizeInByte INTEGER")
        }

        func addChecksumColumn() {
            exec("ALTER TABLE grid_assets ADD COLUMN checksum TEXT")
        }

        func addOrientationColumn() {
            exec("ALTER TABLE grid_assets ADD COLUMN exifOrientation INTEGER")
        }

        func addStackColumns() {
            exec("ALTER TABLE grid_assets ADD COLUMN stackId TEXT")
            exec("ALTER TABLE grid_assets ADD COLUMN isStackChild INTEGER NOT NULL DEFAULT 0")
            exec("ALTER TABLE grid_assets ADD COLUMN stackBadgeText TEXT")
            exec("CREATE INDEX IF NOT EXISTS idx_grid_stack_child ON grid_assets(isStackChild) WHERE isStackChild = 1")
        }

        func addRatingColumn() {
            exec("ALTER TABLE grid_assets ADD COLUMN rating INTEGER")
        }

        if userVersion >= 6 && userVersion < currentVersion {
            // Ein DROP würde hier 165.000 Zeilen verwerfen und den nächsten Kaltstart
            // über den langsamen SwiftData-Pfad erzwingen — für ein paar Spalten ein
            // absurder Preis.
            AppLogger.app.info("GridIndexStore: migrating v\(userVersion) → v\(currentVersion) (ALTER, kein Neuaufbau)")
            if userVersion == 6 { addExifCheckedAtColumn() }
            if userVersion <= 7 { addExifV8Columns() }
            if userVersion <= 8 {
                addChecksumColumn()
                defaults.set(true, forKey: Self.checksumBackfillPendingKey)
            }
            if userVersion <= 9 {
                addOrientationColumn()
                defaults.set(true, forKey: Self.orientationBackfillPendingKey)
            }
            if userVersion <= 10 {
                addStackColumns()
            }
            if userVersion <= 11 {
                addRatingColumn()
            }
            exec("PRAGMA user_version = \(currentVersion)")
        } else if userVersion < currentVersion {
            AppLogger.app.info("GridIndexStore: migrating from v\(userVersion) to v\(currentVersion)")
            exec("DROP TABLE IF EXISTS grid_assets")
            defaults.set(true, forKey: Self.checksumBackfillPendingKey)
            defaults.set(true, forKey: Self.orientationBackfillPendingKey)
            exec("PRAGMA user_version = \(currentVersion)")
        }

        exec("""
            CREATE TABLE IF NOT EXISTS grid_assets (
                id TEXT PRIMARY KEY,
                type TEXT NOT NULL DEFAULT 'IMAGE',
                originalFileName TEXT NOT NULL DEFAULT '',
                fileCreatedAt TEXT NOT NULL,
                fileModifiedAt TEXT NOT NULL,
                isFavorite INTEGER NOT NULL DEFAULT 0,
                isArchived INTEGER NOT NULL DEFAULT 0,
                isTrashed INTEGER NOT NULL DEFAULT 0,
                isHidden INTEGER NOT NULL DEFAULT 0,
                duration TEXT,
                thumbhash TEXT,
                width INTEGER,
                height INTEGER,
                lensModel TEXT,
                cameraModel TEXT,
                city TEXT,
                country TEXT,
                livePhotoVideoId TEXT,
                exifCheckedAt TEXT,
                latitude REAL,
                longitude REAL,
                cameraMake TEXT,
                fileSizeInByte INTEGER,
                checksum TEXT,
                exifOrientation INTEGER,
                stackId TEXT,
                isStackChild INTEGER NOT NULL DEFAULT 0,
                stackBadgeText TEXT,
                rating INTEGER
            )
        """)

        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_stack_child
            ON grid_assets(isStackChild)
            WHERE isStackChild = 1
        """)

        // Partieller Index für `stapelZustand` (`WHERE stackId IS NOT NULL OR isStackChild != 0`):
        // Ohne ihn musste SQLite wegen des `OR stackId IS NOT NULL` alle 100 000+ Zeilen scannen.
        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_stack_any
            ON grid_assets(stackId)
            WHERE stackId IS NOT NULL OR isStackChild != 0
        """)

        // Bedient genau die Arbeitsliste der EXIF-Reparatur und schrumpft mit ihrem
        // Fortschritt, statt über die ganze Tabelle zu liegen.
        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_exif_pending
            ON grid_assets(fileCreatedAt DESC)
            WHERE exifCheckedAt IS NULL AND isTrashed = 0
        """)

        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_camera
            ON grid_assets(cameraModel)
            WHERE cameraModel IS NOT NULL AND isTrashed = 0
        """)

        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_visible
            ON grid_assets(isTrashed, isArchived, isHidden, fileCreatedAt DESC)
        """)

        // Abdeckender Index für alle Timeline-Abfragen mit `isStackChild = 0`
        // (`countVisible`, `loadYearOverview`, `loadMonthOverview`, `offsetOfDate`, …):
        // spart bei 100 000+ Zeilen den Rücksprung in die Haupttabelle nur zur Prüfung
        // von `isStackChild = 0`.
        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_visible_timeline
            ON grid_assets(isTrashed, isArchived, isHidden, isStackChild, fileCreatedAt DESC)
        """)

        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_city
            ON grid_assets(city)
            WHERE city IS NOT NULL AND isTrashed = 0
        """)

        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_country
            ON grid_assets(country)
            WHERE country IS NOT NULL AND isTrashed = 0
        """)

        // Deckt `loadGeoScanRows` vollständig ab: Filter, Reihenfolge *und* alle vier
        // gelesenen Spalten stehen im Index, die Tabelle wird nicht mehr angefasst.
        // `idx_grid_visible` kann das nicht — dessen Einträge tragen bei einer
        // `TEXT PRIMARY KEY`-Tabelle nur die rowid, jede der 155 000 Zeilen bräuchte
        // einen Rücksprung für `latitude`/`longitude`.
        //
        // Die drei Sichtbarkeits-Flags stehen bewusst *vorn* und nicht im Prädikat:
        // So bietet dieser Index dieselbe Gleichheitssuche wie `idx_grid_visible`,
        // nur eben zusätzlich abdeckend.
        //
        // Welchen der beiden SQLite dann nimmt, entscheidet die Abfrage selbst —
        // `geoScanSQL` schreibt ihn per `INDEXED BY` fest (Begründung dort).
        // `GeoIndexScanTests` prüft den Abfrageplan zusätzlich.
        exec("""
            CREATE INDEX IF NOT EXISTS idx_grid_geo_scan
            ON grid_assets(isTrashed, isArchived, isHidden, fileCreatedAt, id, latitude, longitude)
            WHERE exifCheckedAt IS NOT NULL
        """)
    }

    // MARK: - Public API

    /// Batch load of favorites, videos and asset stats — all in a single readQueue.sync block.
    /// Avoids 3 separate blocking dispatches when recomputeDerivedArrays fires.
    func loadDerivedCollections() -> (favorites: [Asset], videos: [Asset], libStats: (images: Int, videos: Int, earliest: String?, latest: String?), favStats: (images: Int, videos: Int, earliest: String?, latest: String?)) {
        var favs: [Asset] = []
        var vids: [Asset] = []
        var libStats = (images: 0, videos: 0, earliest: nil as String?, latest: nil as String?)
        var favStats = (images: 0, videos: 0, earliest: nil as String?, latest: nil as String?)

        readQueue.sync {
            guard let db = readDB else { return }

            // Favorites
            //
            // `isArchived = 0` gehört hier dazu, so wie in die Zählung weiter unten:
            // Liste und Untertitel werden von `recomputeDerivedArrays` gemeinsam
            // gesetzt und stehen in derselben Ansicht übereinander. Ohne den Filter
            // stand eine archivierte Aufnahme im Raster, fehlte aber in „n Fotos".
            // Es ist auch die Menge, die die beiden anderen Wege in dieselben Arrays
            // schreiben: der Rückfallzweig (sichtbarer Pool) und `loadNextLocalPage`
            // (aus `loadVisiblePage`, ebenfalls ohne Archiv).
            let favSQL = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isFavorite = 1 AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                ORDER BY fileCreatedAt DESC
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, favSQL, -1, &stmt, nil) == SQLITE_OK {
                favs.reserveCapacity(1000)
                while sqlite3_step(stmt) == SQLITE_ROW { favs.append(assetFromRow(stmt)) }
                sqlite3_finalize(stmt)
            }

            // Videos — dieselbe Menge wie bei den Favoriten, aus demselben Grund.
            let vidSQL = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE type = 'VIDEO' AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                ORDER BY fileCreatedAt DESC
            """
            stmt = nil
            if sqlite3_prepare_v2(db, vidSQL, -1, &stmt, nil) == SQLITE_OK {
                vids.reserveCapacity(1000)
                while sqlite3_step(stmt) == SQLITE_ROW { vids.append(assetFromRow(stmt)) }
                sqlite3_finalize(stmt)
            }

            // Stats (library)
            let statsSQL = """
                SELECT
                    SUM(CASE WHEN type = 'IMAGE' THEN 1 ELSE 0 END),
                    SUM(CASE WHEN type = 'VIDEO' THEN 1 ELSE 0 END),
                    MIN(fileCreatedAt), MAX(fileCreatedAt)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
            """
            stmt = nil
            if sqlite3_prepare_v2(db, statsSQL, -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    libStats.images   = Int(sqlite3_column_int64(stmt, 0))
                    libStats.videos   = Int(sqlite3_column_int64(stmt, 1))
                    libStats.earliest = columnOptionalText(stmt, 2)
                    libStats.latest   = columnOptionalText(stmt, 3)
                }
                sqlite3_finalize(stmt)
            }

            // Stats (favorites only) — direkt aus dem oben bereits geladenen und
            // absteigend nach `fileCreatedAt` sortierten `favs`-Array bestimmt:
            // spart den vierten Tabellen-Scan und stellt sicher, dass Liste und
            // Untertitel exakt dieselbe Menge zählen.
            if !favs.isEmpty {
                var favImages = 0
                var favVideos = 0
                for asset in favs {
                    if asset.isVideo { favVideos += 1 } else { favImages += 1 }
                }
                favStats.images   = favImages
                favStats.videos   = favVideos
                favStats.latest   = favs.first?.fileCreatedAt
                favStats.earliest = favs.last?.fileCreatedAt
            }
        }
        return (favs, vids, libStats, favStats)
    }

    /// Load all visible (non-trashed, non-archived, non-hidden) assets sorted by date descending.
    /// Returns an empty array if the index is empty (first launch).
    func loadAll() -> [Asset] {
        var result: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }

            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                ORDER BY fileCreatedAt DESC
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            result.reserveCapacity(100_000)

            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(assetFromRow(stmt))
            }
        }
        return result
    }

    /// Load a page of visible assets sorted by date descending.
    func loadVisiblePage(offset: Int, limit: Int) -> [Asset] {
        guard limit > 0, offset >= 0 else { return [] }

        var result: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }

            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                ORDER BY fileCreatedAt DESC
                LIMIT ? OFFSET ?
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int64(stmt, 1, Int64(limit))
            sqlite3_bind_int64(stmt, 2, Int64(offset))

            result.reserveCapacity(limit)
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(assetFromRow(stmt))
            }
        }
        return result
    }

    /// SQLite erlaubt konservativ maximal 999 gebundene Variablen pro Statement.
    static let sqliteVariableChunkSize = 900

    /// Teilt beliebig große ID-Listen in SQLite-sichere Chunks (≤ 900 Variablen).
    static func forEachChunk<T>(
        of items: [T],
        chunkSize: Int = sqliteVariableChunkSize,
        _ body: (ArraySlice<T>) throws -> Void
    ) rethrows {
        guard !items.isEmpty else { return }
        let step = max(1, chunkSize)
        var offset = 0
        while offset < items.count {
            let end = min(offset + step, items.count)
            try body(items[offset..<end])
            offset = end
        }
    }

    /// Load visible assets for a specific ID set.
    ///
    /// Stapel-Kinder (meist die RAW-Hälfte eines Paars) sind standardmäßig
    /// **dabei**: Duplikate, Datum, GPS, Suche und Smart Alben laden darüber
    /// gezielt IDs nach und brauchen jedes Foto. Nur das Raster blendet sie aus
    /// und setzt dafür `ohneStapelKinder`.
    func loadVisible(ids: [String], ohneStapelKinder: Bool = false) -> [Asset] {
        guard !ids.isEmpty else { return [] }

        var result: [Asset] = []
        result.reserveCapacity(ids.count)
        let stapelFilter = ohneStapelKinder ? " AND isStackChild = 0" : ""

        readQueue.sync {
            guard let db = readDB else { return }

            Self.forEachChunk(of: ids) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = """
                    SELECT \(Self.selectColumns)
                    FROM grid_assets
                    WHERE id IN (\(placeholders))
                      AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0\(stapelFilter)
                """

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
                defer { sqlite3_finalize(stmt) }

                for (index, id) in chunk.enumerated() {
                    bindText(stmt, Int32(index + 1), id)
                }

                while sqlite3_step(stmt) == SQLITE_ROW {
                    result.append(assetFromRow(stmt))
                }
            }
        }

        return result
    }

    /// Alle sichtbaren Bilder als IDs — die Kandidatenliste der Bildeinordnung.
    ///
    /// Nur IDs, keine ganzen `Asset`s: Bei ~117 000 Fotos ist der Unterschied
    /// zwischen einer Spalte und 25 Spalten der zwischen Sekunden und Minuten.
    /// Videos bleiben draußen — das Modell bekommt nur Standbilder.
    func idsVisibleImages() -> [String] {
        var result: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT id FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND type = 'IMAGE'
                ORDER BY fileCreatedAt DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { result.append(String(cString: c)) }
            }
        }
        return result
    }

    /// Load archived assets for the archive view.
    func loadArchived() -> [Asset] {
        var result: [Asset] = []
        readQueue.sync {
            guard let db = readDB else { return }

            let sql = """
                SELECT \(Self.selectColumns)
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 1 AND isHidden = 0
                ORDER BY fileCreatedAt DESC
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(assetFromRow(stmt))
            }
        }
        return result
    }

    /// Number of visible assets (non-trashed, non-archived, non-hidden).
    /// Sichtbare Zeilen, oder `0`, wenn die Abfrage nicht durchlief.
    ///
    /// Für Anzeigezwecke reicht das. Wer aus dem Ergebnis eine Entscheidung
    /// ableitet, für die „keine Zeilen" und „nicht gelesen" verschiedene Dinge
    /// bedeuten, nimmt ``countVisibleChecked()``.
    func countVisible() -> Int {
        countVisibleChecked() ?? 0
    }

    /// Wie ``countVisible()``, aber `nil`, wenn die Abfrage nicht durchlief.
    ///
    /// Dieselbe Unterscheidung, die der EXIF-Backfill weiter unten schon trifft
    /// (`rows: [...]?`): Ein Lesefehler sieht sonst aus wie ein leerer Index, und
    /// wer daraus „am Ende angekommen" schließt, schneidet den Rest der Bibliothek
    /// ab. `loadVisiblePage` kann das nicht unterscheiden — diese Zählung schon.
    func countVisibleChecked() -> Int? {
        var result: Int?
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = "SELECT COUNT(*) FROM grid_assets WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                result = Int(sqlite3_column_int64(stmt, 0))
            }
        }
        return result
    }

    /// Die Spaltenliste, die ``assetFromRow(_:)`` erwartet — Reihenfolge ist bindend,
    /// der Reader greift über feste Indizes zu. Stand vor v8 elfmal wörtlich im Code;
    /// eine vergessene Stelle verschiebt lautlos alle Indizes dahinter.
    static let selectColumns = """
        id, type, fileCreatedAt, isFavorite, isArchived, isTrashed, isHidden, \
        duration, thumbhash, width, height, originalFileName, fileModifiedAt, \
        lensModel, cameraModel, city, country, livePhotoVideoId, \
        latitude, longitude, cameraMake, fileSizeInByte, stackId, stackBadgeText, rating
        """

    // MARK: - Helpers

    /// Execute a statement on the write connection (must be called from writeQueue).
    ///
    /// `@discardableResult`, weil fast alle Aufrufer den Rückgabewert bewusst ignorieren
    /// (siehe Klassenkommentar zur Fehlerkonvention). `writeExifV8` und
    /// `clearExifChecked` sind die einzigen beiden Stellen, die ihn prüfen — kleinerer
    /// Eingriff als eine separate geprüfte Exec-Variante nur für diese zwei Aufrufer.
    @discardableResult
    func exec(_ sql: String) -> Int32 {
        sqlite3_exec(writeDB, sql, nil, nil, nil)
    }

    /// Execute a statement on an explicit connection handle.
    private func execOn(_ conn: OpaquePointer?, _ sql: String) {
        sqlite3_exec(conn, sql, nil, nil, nil)
    }

    func columnText(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        if let cStr = sqlite3_column_text(stmt, col) {
            return String(cString: cStr)
        }
        return ""
    }

    func columnOptionalText(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        if sqlite3_column_type(stmt, col) == SQLITE_NULL { return nil }
        if let cStr = sqlite3_column_text(stmt, col) {
            return String(cString: cStr)
        }
        return nil
    }

    func columnOptionalInt(_ stmt: OpaquePointer?, _ col: Int32) -> Int? {
        if sqlite3_column_type(stmt, col) == SQLITE_NULL { return nil }
        return Int(sqlite3_column_int64(stmt, col))
    }

    func columnOptionalDouble(_ stmt: OpaquePointer?, _ col: Int32) -> Double? {
        if sqlite3_column_type(stmt, col) == SQLITE_NULL { return nil }
        return sqlite3_column_double(stmt, col)
    }

    func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
        _ = value.withCString { cStr in
            sqlite3_bind_text(stmt, idx, cStr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }

    func bindOptionalText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            bindText(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    func bindOptionalInt(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int64(stmt, idx, Int64(value))
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    /// `REAL`-Binder für die v8-Spalten `latitude`/`longitude`. Genutzt von `upsert`,
    /// `upsertFromCache` und dem einmaligen `backfillExifV8`.
    func bindOptionalDouble(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    func assetFromRow(_ stmt: OpaquePointer?) -> Asset {
        let lensModel    = columnOptionalText(stmt, 13)
        let cameraModel  = columnOptionalText(stmt, 14)
        let city         = columnOptionalText(stmt, 15)
        let country      = columnOptionalText(stmt, 16)
        return Asset(
            id: columnText(stmt, 0),
            type: AssetType(rawValue: columnText(stmt, 1)) ?? .other,
            originalFileName: columnText(stmt, 11),
            fileCreatedAt: columnText(stmt, 2),
            fileModifiedAt: columnText(stmt, 12),
            isFavorite: sqlite3_column_int(stmt, 3) != 0,
            isArchived: sqlite3_column_int(stmt, 4) != 0,
            duration: columnOptionalText(stmt, 7),
            thumbhash: columnOptionalText(stmt, 8),
            isTrashed: sqlite3_column_int(stmt, 5) != 0,
            exifInfo: ExifInfo(
                make: columnOptionalText(stmt, 20), model: cameraModel,
                exifImageWidth: columnOptionalInt(stmt, 9),
                exifImageHeight: columnOptionalInt(stmt, 10),
                fileSizeInByte: columnOptionalInt(stmt, 21),
                city: city, state: nil, country: country,
                latitude: columnOptionalDouble(stmt, 18),
                longitude: columnOptionalDouble(stmt, 19),
                focalLength: nil, fNumber: nil, iso: nil, exposureTime: nil,
                lensModel: lensModel,
                rating: columnOptionalInt(stmt, 24)
            ),
            width: columnOptionalInt(stmt, 9),
            height: columnOptionalInt(stmt, 10),
            stackId: columnOptionalText(stmt, 22),
            stackBadgeText: columnOptionalText(stmt, 23),
            livePhotoVideoId: columnOptionalText(stmt, 17)
        )
    }
}
