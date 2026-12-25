import Foundation
import SQLite3
import SwiftData

extension GridIndexStore {

    // MARK: - Einmaliger Nachlauf für die EXIF-Orientierung

    /// Marke: Die EXIF-Zeilen müssen einmal neu geholt werden, weil sie beim ersten Mal
    /// ohne `orientation` kamen und die Maße im Index deshalb die rohen Sensorwerte sind.
    ///
    /// Gesetzt bei der Migration auf Schema v10, gelöscht nach einem nachweislich
    /// vollständigen Replay. Liegt neben den anderen Marken in UserDefaults — eine
    /// Fortschrittsmarke rechtfertigt keine eigene Tabelle.
    static let orientationBackfillPendingKey = "gridIndex.orientationBackfillPending"

    static func isOrientationBackfillPending(defaults: UserDefaults = AppEnvironment.defaults) -> Bool {
        defaults.bool(forKey: Self.orientationBackfillPendingKey)
    }

    func isOrientationBackfillPending() -> Bool {
        Self.isOrientationBackfillPending(defaults: defaults)
    }

    func clearOrientationBackfillPending() {
        defaults.removeObject(forKey: Self.orientationBackfillPendingKey)
        defaults.removeObject(forKey: Self.orientationBackfillAttemptsKey)
    }

    /// Ob die Orientierung nachweislich überall nachgezogen ist.
    ///
    /// Gefragt wird nur nach Zeilen, die schon einmal EXIF gesehen haben
    /// (`exifCheckedAt IS NOT NULL`): Für alle anderen steht der Nachlauf ohnehin noch
    /// bevor, und ihr `NULL` sagt nichts über den Erfolg des Replays.
    ///
    /// - `true`: Es gibt geprüfte Zeilen und keine davon ohne `exifOrientation`.
    /// - `false`: Es fehlen welche — oder es gibt noch gar keine geprüfte Zeile. Leer
    ///   heißt hier nicht fertig, sondern „zu früh": Ein laufender Neuaufbau aus
    ///   SwiftData füllt gleich Zeilen ohne Orientierung nach.
    /// - `nil`: Index nicht lesbar; weder Marke fällen noch Replay anstoßen.
    func orientationColumnComplete() -> Bool? {
        var result: Bool?
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            let sql = """
                SELECT EXISTS(SELECT 1 FROM grid_assets WHERE exifCheckedAt IS NOT NULL),
                       EXISTS(SELECT 1 FROM grid_assets
                              WHERE exifCheckedAt IS NOT NULL AND exifOrientation IS NULL)
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                let hatGeprüfte = sqlite3_column_int(stmt, 0) != 0
                let hatLücken = sqlite3_column_int(stmt, 1) != 0
                result = hatGeprüfte && !hatLücken
            }
        }
        return result
    }

    static let orientationBackfillAttemptsKey = "gridIndex.orientationBackfillAttempts"

    static let orientationBackfillMaxAttempts = 3

    func registerOrientationBackfillFailure() -> Int {
        let next = defaults.integer(forKey: Self.orientationBackfillAttemptsKey) + 1
        defaults.set(next, forKey: Self.orientationBackfillAttemptsKey)
        return next
    }

    /// Versuchsbudget für den Checkpoint-Reset-Replay: Ein dauerhaft
    /// scheiternder Replay (Netzwerk, Server-Fehler) soll nicht bei jedem
    /// Sync unbegrenzt erneut zünden. Zähler liegt neben der Marke in
    /// UserDefaults — gleiche Begründung, keine Schema-Migration für einen
    /// Fortschrittszähler.
    static let checksumBackfillAttemptsKey = "gridIndex.checksumBackfillAttempts"

    /// Nach der wievielten Runde die SyncEngine die Reißleine zieht und die
    /// Marke unabhängig vom Ausgang fallen lässt.
    static let checksumBackfillMaxAttempts = 3

    /// Erhöht den Fehlschlag-Zähler und liefert den neuen Stand — der Aufrufer
    /// vergleicht ihn gegen `checksumBackfillMaxAttempts`.
    func registerChecksumBackfillFailure() -> Int {
        let next = defaults.integer(forKey: Self.checksumBackfillAttemptsKey) + 1
        defaults.set(next, forKey: Self.checksumBackfillAttemptsKey)
        return next
    }

    /// Marker gegen Doppelläufe. Bewusst in UserDefaults statt in SwiftData — ein Feld
    /// an `SyncState` wäre eine Schema-Migration, und die ist für eine einmalige
    /// Fortschrittsmarke der falsche Preis. `ExifRepairModel` hält seinen Resume-Cursor
    /// aus demselben Grund hier.
    ///
    /// Bewusst `internal` statt `private`: `GridIndexStoreTests` liest den Marker über
    /// `@testable import` direkt aus, um den Store-Reset-Schutz zu prüfen (Marker bleibt
    /// nach einem abgebrochenen Lauf ungesetzt). `@testable` schaltet nur auf `internal`
    /// hoch, nicht auf `private` — die Sichtbarkeit ist also absichtlich so gewählt und
    /// keine übersehene Aufräumarbeit.
    static let exifV8BackfillKey = "gridIndex.exifV8BackfillDone"

    /// Ob der einmalige v8-Backfill nachweislich durchgelaufen ist — und damit, ob die
    /// Invariante **`exifCheckedAt IS NOT NULL` ⟹ EXIF-Spalten autoritativ** gilt.
    ///
    /// Vorbedingung für jede Auswertung des EXIF-Gates (siehe
    /// `SmartAlbumEvaluator.resolveExifGate`): Direkt nach der v8-Migration tragen
    /// zehntausende Zeilen einen Prüfzeitpunkt bei leeren EXIF-Spalten.
    /// `idsMissingExifCheck` meldet die als geprüft, `latitude` ist trotzdem `NULL` —
    /// „hat kein GPS" träfe dann fast die gesamte Bibliothek. Das Fenster kann lang
    /// sein: Der Backfill läuft mit `.background`-QoS hinter dem Kaltstart-Sync.
    ///
    /// Bewusst **nicht** in `idsMissingExifCheck` selbst geprüft: `ExifRepairModel`
    /// benutzt die Methode während genau dieses Fensters und würde sonst fälschlich
    /// „Index nicht lesbar" melden.
    ///
    /// - Parameter defaults: nur für Tests injizierbar; die App nutzt
    ///   `AppEnvironment.defaults`.
    static func exifV8BackfillComplete(defaults: UserDefaults = AppEnvironment.defaults) -> Bool {
        defaults.bool(forKey: exifV8BackfillKey)
    }

    /// Chunk-Größe für den Backfill: so viele IDs pro `#Predicate`-Fetch und pro
    /// Lese-Seite. Bewusst identisch zum erprobten Maß in `SyncEngine` — dasselbe
    /// `Set<String>.contains`-Muster läuft dort mit maximal 1 000 IDs.
    private static let exifV8ChunkSize = 1_000

    /// Füllt `latitude`, `longitude`, `cameraMake` und `fileSizeInByte` einmalig aus
    /// SwiftData nach — `CachedAsset` trägt die Werte bereits.
    ///
    /// Stellt die Invariante her, auf der alle „hat kein X"-Regeln beruhen:
    /// **`exifCheckedAt IS NOT NULL` ⟹ alle EXIF-Spalten sind autoritativ.**
    /// Direkt nach der v8-Migration gilt sie nicht — die neuen Spalten sind leer,
    /// `exifCheckedAt` steht aber bei vielen Zeilen. Ohne diesen Lauf würde jedes
    /// Asset mit gesetztem `exifCheckedAt` fälschlich als „hat kein GPS" gelten.
    ///
    /// Rein lokal, kein Server-Roundtrip. Der frühere Voll-Backfill über die API wurde
    /// wegen genau dieser Kosten entfernt (der damalige Ersatz dafür war
    /// `SyncEngine.exifCatchUp`; heute liefert `AssetExifsV1` im Sync-Stream EXIF direkt).
    ///
    /// Zeilen ohne passenden `CachedAsset` bekommen `exifCheckedAt = NULL` und fallen
    /// damit an die bestehende EXIF-Reparatur zurück, statt die Invariante zu brechen.
    ///
    /// Der Lauf passiert genau **einmal im App-Leben**; alles, was dabei schiefgeht,
    /// bliebe dauerhaft falsch. Deshalb wird der Marker erst gesetzt, wenn der Lauf
    /// nachweislich vollständig war: Ist der Index nicht lesbar, scheitert ein
    /// SwiftData-Fetch oder ein SQL-`prepare`, bleibt er ungesetzt und der nächste
    /// Start wiederholt. Das ist gefahrlos, weil der Backfill nur *füllt* (siehe
    /// `writeExifV8`) und deshalb idempotent ist.
    ///
    /// - Parameter defaults: nur für Tests injizierbar; die App nutzt
    ///   `AppEnvironment.defaults`.
    func backfillExifV8(from container: ModelContainer, defaults: UserDefaults = AppEnvironment.defaults) async {
        guard !Self.exifV8BackfillComplete(defaults: defaults) else { return }

        let alreadyRunning = backfillInProgress.withLock { running -> Bool in
            if running { return true }
            running = true
            return false
        }
        guard !alreadyRunning else {
            AppLogger.app.info("EXIF-v8-Backfill: läuft bereits — zweiter Aufruf übersprungen")
            return
        }
        defer { backfillInProgress.withLock { $0 = false } }

        // Schutz vor einem geleerten/zurückgesetzten SwiftData-Store (siehe
        // `SyncEngine.performSync`, Store-Reset-Erkennung um Zeile 304): Dieser Backfill
        // startet aus `ContentView.task` und kann damit vor dem ersten Sync-Lauf laufen —
        // vor der Erkennung dort. Ohne diese Prüfung deutete jede Zeile „kein CachedAsset
        // gefunden" als „verwaist", der Lauf setzte `exifCheckedAt` über die gesamte
        // Bibliothek auf NULL und markierte sich danach trotzdem als vollständig, weil
        // dabei kein Fehler auftrat — der einmalige Lauf wäre verbraucht, ohne je etwas
        // Sinnvolles getan zu haben. Gleicher Schwellenwert wie in `SyncEngine`, damit
        // beide Stellen dieselbe Vorstellung von „deutlich weniger" haben.
        let gridCount = totalAssetCount()
        do {
            let cachedCount = await Task.detached(priority: .utility) { () -> Int in
                // `?? 0` ist hier die **sichere** Richtung: Ein Lesefehler führt zum
                // Abbruch, und der Marker bleibt ungesetzt. Im `SyncEngine` ist es
                // umgekehrt — dort löste eine Null einen Komplett-Neuabgleich aus und
                // musste eigens abgesichert werden. Gemeinsam ist beiden nur der
                // Schwellenwert, nicht die Deutung des Fehlers.
                let ctx = ModelContext(container)
                return (try? ctx.fetchCount(FetchDescriptor<CachedAsset>())) ?? 0
            }.value
            guard !Self.swiftDataLooksSmaller(cachedCount: cachedCount, gridCount: gridCount) else {
                AppLogger.app.error("EXIF-v8-Backfill abgebrochen: SwiftData wirkt leer oder zurückgesetzt (cached=\(cachedCount), grid=\(gridCount)) — Marker bleibt ungesetzt, der nächste Start wiederholt")
                return
            }
        }

        var seen = 0
        var filled = 0
        var orphanedTotal = 0
        var incomplete = false
        var cursor = ""

        AppLogger.app.info("EXIF-v8-Backfill gestartet")

        while true {
            // Seitenweise lesen: ein voller Tabellenscan über ~155 000 Zeilen würde die
            // readQueue (.userInitiated) am Stück blockieren — genau die Queue, die
            // parallel den Timeline-Kaltstart bedient.
            guard let chunk = assetIdPage(after: cursor, limit: Self.exifV8ChunkSize) else {
                AppLogger.app.error("EXIF-v8-Backfill abgebrochen: Grid-Index nicht lesbar — Marker bleibt ungesetzt")
                return
            }
            guard let last = chunk.last else { break }
            cursor = last
            seen += chunk.count

            let idSet = Set(chunk)
            let rows: [(String, Double?, Double?, String?, Int?)]? =
                await Task.detached(priority: .utility) {
                    let ctx = ModelContext(container)
                    ctx.autosaveEnabled = false
                    let descriptor = FetchDescriptor<CachedAsset>(
                        predicate: #Predicate { idSet.contains($0.assetId) }
                    )
                    do {
                        return try ctx.fetch(descriptor).map {
                            ($0.assetId, $0.latitude, $0.longitude, $0.cameraMake, $0.fileSizeInByte)
                        }
                    } catch {
                        AppLogger.app.error("EXIF-v8-Backfill: SwiftData-Fetch fehlgeschlagen: \(error.localizedDescription)")
                        return nil
                    }
                }.value

            // Fetch fehlgeschlagen: diesen Chunk komplett auslassen. Die Zeilen jetzt als
            // verwaist zu behandeln, würde 1 000 intakte EXIF-Prüfungen verwerfen.
            guard let rows else {
                incomplete = true
                continue
            }

            if let changed = writeExifV8(rows) {
                filled += changed
            } else {
                incomplete = true
            }

            // Pro Chunk aufräumen statt am Ende — sonst stünden im schlimmsten Fall
            // alle 155 000 IDs gleichzeitig im Speicher.
            let orphaned = Array(idSet.subtracting(rows.map(\.0)))
            if !orphaned.isEmpty {
                orphanedTotal += orphaned.count
                if !clearExifChecked(ids: orphaned) {
                    incomplete = true
                }
            }
        }

        if orphanedTotal > 0 {
            AppLogger.app.info("EXIF-v8-Backfill: \(orphanedTotal) Zeilen ohne CachedAsset — zurück in die EXIF-Reparatur")
        }

        guard !incomplete else {
            AppLogger.app.error("EXIF-v8-Backfill unvollständig: \(seen) Zeilen geprüft, \(filled) ergänzt — Marker bleibt ungesetzt, der nächste Start wiederholt")
            return
        }

        defaults.set(true, forKey: Self.exifV8BackfillKey)
        AppLogger.app.info("EXIF-v8-Backfill fertig: \(seen) Zeilen geprüft, \(filled) ergänzt, \(orphanedTotal) offen")

        // Die Oberfläche neu laden lassen — aus zwei Gründen, die beide sonst bis zum
        // nächsten Ansichtswechsel liegen blieben:
        // 1. Offene Smart-Album-Ansichten zeigen das „Backfill läuft"-Band und rechnen
        //    mit einem Gate, das den gesamten Pool als ungeprüft führt.
        // 2. Der In-Memory-Asset-Pool wurde vor dem Backfill geladen — seine
        //    `exifInfo`-Felder sind noch leer, obwohl der Index jetzt gefüllt ist.
        // Der userInfo-lose Post nimmt in LibraryViewModel den Fallback-Zweig
        // (`loadAssetsFromCache()`), der beides erledigt: Pool neu aus dem Index laden
        // und `forceRefreshTrigger` bumpen, worauf `SmartAlbumDetailView.task(id:)`
        // das Gate neu auflöst.
        await MainActor.run {
            NotificationCenter.default.post(name: .assetsDidChange, object: nil)
        }
    }

    /// Eine nach `id` sortierte Seite von Asset-IDs, beginnend hinter `after`.
    ///
    /// Keyset- statt OFFSET-Paginierung: Sie kommt ohne wachsenden Vorlauf-Scan aus und
    /// bleibt stabil, wenn während des Laufs Zeilen eingefügt oder gelöscht werden.
    ///
    /// Kein `isTrashed`-Filter: Papierkorb-Zeilen behalten ihr `exifCheckedAt`. Würden
    /// sie ausgelassen, hätte ein wiederhergestelltes Asset danach dauerhaft gesetztes
    /// `exifCheckedAt` bei leeren EXIF-Spalten — `upsertFromSync` setzt beim Restore nur
    /// `isTrashed = 0` und rührt die EXIF-Spalten bewusst nicht an.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist — ein leeres Array bedeutet
    ///   dagegen „fertig". Der Aufrufer muss beides unterscheiden können.
    private func assetIdPage(after: String, limit: Int) -> [String]? {
        var result: [String]?
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            let sql = "SELECT id FROM grid_assets WHERE id > ? ORDER BY id LIMIT ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, after)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            var page: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let raw = sqlite3_column_text(stmt, 0) {
                    page.append(String(cString: raw))
                }
            }
            result = page
        }
        return result
    }

    /// Schreibt die EXIF-Momentaufnahme aus SwiftData in den Index — **nur in leere
    /// Spalten**.
    ///
    /// Die Bedingung ist keine Optimierung, sondern die Absicherung gegen ein Rennen:
    /// Zwischen Lesen (T0) und Schreiben (T0+Δ) kann `AssetExifsV1` im Sync-Stream
    /// frisches EXIF vom Server in dieselbe Zeile geschrieben haben. Ohne die Bedingung setzte
    /// der Backfill es mit seiner veralteten Momentaufnahme wieder auf `NULL` — und weil
    /// `exifCheckedAt` dabei gesetzt bleibt, sähe die EXIF-Reparatur die Zeile nie
    /// wieder. Steht bereits ein Wert, ist er autoritativ; kein legitimer Fall geht
    /// dadurch verloren.
    ///
    /// - Returns: Zahl der tatsächlich geänderten Zeilen, oder `nil`, wenn die
    ///   Datenbankverbindung nicht offen war, das Statement nicht vorbereitet werden
    ///   konnte, `BEGIN`/`COMMIT` fehlschlug oder ein `sqlite3_step` nicht `SQLITE_DONE`
    ///   lieferte — all das lässt den Marker in `backfillExifV8` ungesetzt.
    ///
    /// Prüft `BEGIN`/`COMMIT` und jedes `sqlite3_step`, obwohl das sonst in dieser Klasse
    /// nicht Konvention ist (siehe Klassenkommentar). Der Unterschied: jede andere
    /// Methode hier wird bei Bedarf erneut aufgerufen — dieser Backfill läuft
    /// nachweislich genau einmal im App-Leben. Genau das ist im Produktivbetrieb
    /// schiefgegangen: Der erste Lauf über die reale Bibliothek (155 905 Zeilen) fiel in
    /// eine hohe Systemlast (Migration + parallel laufender Sync), brauchte 3,5 Minuten,
    /// schrieb dabei still **null** Zeilen — mit hoher Wahrscheinlichkeit ein
    /// `SQLITE_BUSY` bei `sqlite3_step` oder ein fehlgeschlagenes `COMMIT`, beides damals
    /// ungeprüft — und markierte sich trotzdem als vollständig. Ein zweiter Lauf (nach
    /// manuellem Löschen des Markers) schrieb in 34 Sekunden alle 155 897 Werte korrekt.
    /// Ohne diese Prüfung bleibt ein solcher Fehlschlag für immer unsichtbar, weil der
    /// einmalige Lauf dann bereits verbraucht ist.
    private func writeExifV8(_ rows: [(String, Double?, Double?, String?, Int?)]) -> Int? {
        guard !rows.isEmpty else { return 0 }
        var changed: Int?
        writeQueue.sync {
            guard let db else { return }
            guard exec("BEGIN TRANSACTION") == SQLITE_OK else {
                AppLogger.app.error("EXIF-v8-Backfill: BEGIN TRANSACTION fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            let sql = """
                UPDATE grid_assets
                SET latitude = ?, longitude = ?, cameraMake = ?, fileSizeInByte = ?
                WHERE id = ?
                  AND latitude IS NULL AND longitude IS NULL
                  AND cameraMake IS NULL AND fileSizeInByte IS NULL
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("EXIF-v8-Backfill: UPDATE konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                exec("ROLLBACK"); return
            }
            defer { sqlite3_finalize(stmt) }

            var count = 0
            var stepFailed = false
            for (id, lat, lon, make, size) in rows {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindOptionalDouble(stmt, 1, lat)
                bindOptionalDouble(stmt, 2, lon)
                bindOptionalText(stmt, 3, make)
                bindOptionalInt(stmt, 4, size)
                bindText(stmt, 5, id)
                let stepResult = sqlite3_step(stmt)
                guard stepResult == SQLITE_DONE else {
                    // Einmalig pro Chunk loggen, nicht pro Zeile — bei SQLITE_BUSY unter
                    // Last würde sonst derselbe Fehler bis zu 1 000-mal geloggt.
                    AppLogger.app.error("EXIF-v8-Backfill: UPDATE-step fehlgeschlagen (code=\(stepResult)): \(String(cString: sqlite3_errmsg(db)))")
                    stepFailed = true
                    break
                }
                // Ehrlich zählen: `rows.count` wären die *geholten* CachedAssets, nicht
                // die geänderten Zeilen.
                count += Int(sqlite3_changes(db))
            }

            guard !stepFailed else {
                exec("ROLLBACK")
                return
            }

            guard exec("COMMIT") == SQLITE_OK else {
                AppLogger.app.error("EXIF-v8-Backfill: COMMIT fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                exec("ROLLBACK")
                return
            }
            changed = count
        }
        return changed
    }

    /// Nimmt die übergebenen IDs zurück in die Arbeitsliste der EXIF-Reparatur.
    ///
    /// - Returns: `false`, wenn der Index nicht schreibbar war, ein Statement nicht
    ///   vorbereitet werden konnte, `BEGIN`/`COMMIT` fehlschlug oder ein `sqlite3_step`
    ///   nicht `SQLITE_DONE` lieferte — dann ist die v8-Invariante für diese IDs noch
    ///   nicht hergestellt und der Backfill darf sich nicht als fertig markieren.
    ///
    /// Dieselbe Härtung wie `writeExifV8` und aus demselben Grund: Diese Methode läuft
    /// nur innerhalb des einmaligen Backfills (siehe dortiger Kommentar zum
    /// Produktivvorfall — erster Lauf schrieb still 0 Zeilen und markierte sich trotzdem
    /// als vollständig). Andere Methoden dieser Klasse prüfen `sqlite3_step` bewusst
    /// nicht; hier ist das anders, weil ein stiller Fehlschlag den Marker setzen und den
    /// einmaligen Lauf verbrauchen würde, ohne dass er je wiederholt wird.
    private func clearExifChecked(ids: [String]) -> Bool {
        guard !ids.isEmpty else { return true }
        var ok = false
        writeQueue.sync {
            guard let db else { return }
            guard exec("BEGIN TRANSACTION") == SQLITE_OK else {
                AppLogger.app.error("EXIF-v8-Backfill: clearExifChecked BEGIN TRANSACTION fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            var allPrepared = true
            var offset = 0
            while offset < ids.count {
                let chunk = Array(ids[offset..<min(offset + 900, ids.count)])
                offset += chunk.count
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "UPDATE grid_assets SET exifCheckedAt = NULL WHERE id IN (\(placeholders))"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    AppLogger.app.error("EXIF-v8-Backfill: clearExifChecked konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                    allPrepared = false
                    continue
                }
                defer { sqlite3_finalize(stmt) }
                for (index, id) in chunk.enumerated() {
                    bindText(stmt, Int32(index + 1), id)
                }
                let stepResult = sqlite3_step(stmt)
                guard stepResult == SQLITE_DONE else {
                    // Einmalig pro Chunk loggen, nicht pro Zeile/Batch — sonst könnte
                    // SQLITE_BUSY unter Last denselben Fehler mehrfach wiederholen.
                    AppLogger.app.error("EXIF-v8-Backfill: clearExifChecked-step fehlgeschlagen (code=\(stepResult)): \(String(cString: sqlite3_errmsg(db)))")
                    allPrepared = false
                    continue
                }
            }
            guard allPrepared else {
                exec("ROLLBACK")
                return
            }
            guard exec("COMMIT") == SQLITE_OK else {
                AppLogger.app.error("EXIF-v8-Backfill: clearExifChecked COMMIT fehlgeschlagen: \(String(cString: sqlite3_errmsg(db)))")
                exec("ROLLBACK")
                return
            }
            ok = true
        }
        return ok
    }

    /// Total non-trashed asset count in the grid index (used for store-reset detection).
    ///
    /// `readDB` ausdrücklich, nicht die Kurzform `guard let db`: `db` ist der Alias
    /// für die **Schreib**verbindung und laut ihrer eigenen Dokumentation nur auf
    /// `writeQueue` zu benutzen. Diese Funktion läuft auf `readQueue` — die Kurzform
    /// griff hier also über die falsche Queue auf die Schreibverbindung zu, während
    /// nebenan ein Upsert auf derselben Verbindung laufen konnte. Es war die einzige
    /// Lesefunktion der Klasse mit diesem Fehler; alle anderen binden `readDB`.
    func totalAssetCount() -> Int {
        readQueue.sync {
            guard let db = readDB else { return 0 }
            var stmt: OpaquePointer?
            let sql = "SELECT COUNT(*) FROM grid_assets WHERE isTrashed = 0"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }
    }

    func distinctCameraModels() -> [String] {
        var result: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT DISTINCT cameraModel
                FROM grid_assets
                WHERE cameraModel IS NOT NULL AND isTrashed = 0
                ORDER BY cameraModel ASC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(columnText(stmt, 0))
            }
        }
        return result
    }

    /// Liefert alle Kameramodelle absteigend nach Fotoanzahl aus dem lokalen Index.
    func distinctCameraModelsWithCounts() -> [(model: String, count: Int)] {
        var result: [(String, Int)] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT cameraModel, COUNT(*) AS cnt
                FROM grid_assets
                WHERE cameraModel IS NOT NULL AND cameraModel != '' AND isTrashed = 0
                GROUP BY cameraModel
                ORDER BY cnt DESC, cameraModel ASC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append((columnText(stmt, 0), Int(sqlite3_column_int(stmt, 1))))
            }
        }
        return result
    }

    /// Wie ``distinctCameraModels()``, für den Hersteller. Die Suche bildet „Leica" damit
    /// auf alle Schreibweisen im Bestand ab („LEICA CAMERA AG", „LEICA").
    func distinctCameraMakes() -> [String] {
        var result: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT DISTINCT cameraMake
                FROM grid_assets
                WHERE cameraMake IS NOT NULL AND isTrashed = 0
                ORDER BY cameraMake ASC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(columnText(stmt, 0))
            }
        }
        return result
    }

    /// Distinct non-null cities in the index, sorted by frequency (most photos first).
    /// Used for `place:` token suggestions in Search.
    ///
    /// Standardmäßig **ohne** Deckel: Mit `limit: 50` waren nur die 50 häufigsten Orte
    /// als Chip wählbar, alles darunter gab es in der Suche schlicht nicht — gemessen
    /// 719 von 769 Orten und damit 35 751 Fotos. 769 Zeichenketten im Speicher sind
    /// nichts, die Abfrage lief ohnehin schon.
    func distinctCities(limit: Int? = nil) -> [(city: String, count: Int)] {
        var result: [(String, Int)] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT city, COUNT(*) AS n
                FROM grid_assets
                WHERE city IS NOT NULL AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                GROUP BY city
                ORDER BY n DESC
                LIMIT ?
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(limit ?? -1))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let city  = columnText(stmt, 0)
                let count = Int(sqlite3_column_int64(stmt, 1))
                result.append((city, count))
            }
        }
        return result
    }

    /// Distinct non-null countries in the index, sorted by frequency (most photos first).
    /// Used for `country:` token suggestions in Search.
    ///
    /// Ohne Deckel wie `distinctCities`. Die frühere Grenze von 30 hat nie gebissen
    /// (gemessen 25 Länder) — sie hätte es irgendwann still getan.
    func distinctCountries(limit: Int? = nil) -> [(country: String, count: Int)] {
        var result: [(String, Int)] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT country, COUNT(*) AS n
                FROM grid_assets
                WHERE country IS NOT NULL AND isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                GROUP BY country
                ORDER BY n DESC
                LIMIT ?
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(limit ?? -1))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let country = columnText(stmt, 0)
                let count   = Int(sqlite3_column_int64(stmt, 1))
                result.append((country, count))
            }
        }
        return result
    }

    /// Delete assets by ID.
    func delete(ids: [String]) {
        guard !ids.isEmpty else { return }
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = "DELETE FROM grid_assets WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for id in ids {
                sqlite3_reset(stmt)
                bindText(stmt, 1, id)
                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Mark assets as trashed by ID (soft delete).
    func markTrashed(ids: [String]) {
        guard !ids.isEmpty else { return }
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = "UPDATE grid_assets SET isTrashed = 1 WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for id in ids {
                sqlite3_reset(stmt)
                bindText(stmt, 1, id)
                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// All asset IDs currently flagged as trashed in the grid index. Used by
    /// deletion reconciliation to also heal entries whose flag diverged from
    /// SwiftData.
    func allTrashedIds() -> [String] {
        var result = [String]()
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = "SELECT id FROM grid_assets WHERE isTrashed = 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cString = sqlite3_column_text(stmt, 0) {
                    result.append(String(cString: cString))
                }
            }
        }
        return result
    }

    /// Clear the trashed flag for assets that turned out to be alive on the
    /// server (deletion-reconcile self-healing).
    func unmarkTrashed(ids: [String]) {
        guard !ids.isEmpty else { return }
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = "UPDATE grid_assets SET isTrashed = 0 WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for id in ids {
                sqlite3_reset(stmt)
                bindText(stmt, 1, id)
                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Remove assets from the visible grid (moves to trash in SQLite).
    /// Use this for optimistic local delete — matches what Immich does server-side.
    func removeAssets(ids: [String]) {
        markTrashed(ids: ids)
    }


    /// Update the favorite status of an asset natively in SQLite
    func updateFavorite(id: String, isFavorite: Bool) {
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = "UPDATE grid_assets SET isFavorite = ? WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int(stmt, 1, isFavorite ? 1 : 0)
            bindText(stmt, 2, id)
            sqlite3_step(stmt)

            exec("COMMIT")
        }
    }

    /// Aktualisiert die Sterne-Bewertung (`1...5`, bzw. `0` → `NULL`) für mehrere Assets
    /// auf der seriellen Write-Queue.
    func updateRating(assetIds: [String], rating: Int) {
        guard !assetIds.isEmpty else { return }
        let storedRating = RatingShortcut.normalizedRating(rating)
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = "UPDATE grid_assets SET rating = ? WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for id in assetIds {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindOptionalInt(stmt, 1, storedRating)
                bindText(stmt, 2, id)
                sqlite3_step(stmt)
            }

            exec("COMMIT")
        }
    }

    /// Liest den aktuellen `isFavorite`-Zustand der angegebenen Asset-IDs aus SQLite.
    func favoriteStates(for ids: [String]) -> [String: Bool] {
        guard !ids.isEmpty else { return [:] }
        var result: [String: Bool] = [:]
        result.reserveCapacity(ids.count)
        readQueue.sync {
            guard let db = readDB else { return }
            Self.forEachChunk(of: ids) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "SELECT id, isFavorite FROM grid_assets WHERE id IN (\(placeholders))"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
                defer { sqlite3_finalize(stmt) }
                for (index, id) in chunk.enumerated() {
                    bindText(stmt, Int32(index + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let c = sqlite3_column_text(stmt, 0) {
                        let id = String(cString: c)
                        let isFav = sqlite3_column_int(stmt, 1) != 0
                        result[id] = isFav
                    }
                }
            }
        }
        return result
    }

    /// Update the archive status of an asset natively in SQLite
    func updateArchive(id: String, isArchived: Bool) {
        writeQueue.sync {
            guard let db else { return }

            exec("BEGIN TRANSACTION")

            let sql = "UPDATE grid_assets SET isArchived = ? WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                exec("ROLLBACK")
                return
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int(stmt, 1, isArchived ? 1 : 0)
            bindText(stmt, 2, id)
            sqlite3_step(stmt)

            exec("COMMIT")
        }
    }

    // MARK: - GPS-Abgleich

    /// Die Abfrage des Geo-Scans. Als Konstante, damit der Abfrageplan-Test
    /// (`GeoIndexScanTests`) exakt dieselbe Abfrage prüft, die auch läuft.
    ///
    /// `strftime` statt `Asset.createdDate(from:)`: 155 000 `ISO8601DateFormatter`-Aufrufe
    /// kosten je nach Maschine 0,3–0,8 Sekunden reinen Foundation-Overhead. SQLite liest
    /// das ISO-Format nativ und liefert Epochensekunden in C. Sekundenauflösung genügt —
    /// die Schwellen des Abgleichs sind in Minuten.
    ///
    /// `exifCheckedAt IS NOT NULL` ist die tragende Bedingung: Ohne sie kämen Assets in
    /// die Auswertung, nach deren EXIF nie gefragt wurde. Deren `latitude` ist per
    /// Definition `NULL` — sie wären also falsche Waisen und bekämen fremde Koordinaten
    /// aufgeschrieben. Dieselbe Regel wie bei `SmartAlbumEvaluator.hasNoLocation`.
    ///
    /// `INDEXED BY` ist hier bewusst gesetzt und nicht vorsorglich: Ohne die Angabe
    /// wählt SQLite `idx_grid_visible`. Beide Indizes bieten dieselbe Gleichheitssuche
    /// auf den drei Flags, aber nur dieser deckt zusätzlich `latitude`/`longitude` ab.
    /// Der Planer erkennt den Unterschied erst mit `ANALYZE`-Statistiken — und ein
    /// globales `ANALYZE` über 155 000 Zeilen würde die Pläne *aller* anderen Abfragen
    /// dieser Klasse mitverändern, was ein zu breiter Eingriff für dieses eine Problem
    /// wäre. Nachgemessen: ohne Angabe `idx_grid_visible`, mit `ANALYZE` bzw. mit
    /// `INDEXED BY` der hier gewünschte Index.
    ///
    /// Angenehmer Nebeneffekt: Weicht die `WHERE`-Bedingung je vom Prädikat des
    /// partiellen Index ab, scheitert schon `sqlite3_prepare_v2` mit „no query
    /// solution" — der lautlose Rückfall auf einen vollen Tabellenscan ist damit
    /// ausgeschlossen.
    private static let geoScanSQL = """
        SELECT id, CAST(strftime('%s', fileCreatedAt) AS INTEGER), latitude, longitude
        FROM grid_assets INDEXED BY idx_grid_geo_scan
        WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND exifCheckedAt IS NOT NULL
        ORDER BY fileCreatedAt ASC
    """

    /// Die schlanke Projektion für den GPS-Abgleich: vier Spalten statt der 22 aus
    /// `selectColumns`.
    ///
    /// Bewusst **nicht** über `assetFromRow`: das baut je Zeile einen `Asset` samt
    /// verschachteltem 15-Feld-`ExifInfo`. Über 155 000 Zeilen sind das zig Megabyte
    /// und eine knappe Million Retain/Release-Paare für vier Werte.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist. Ein leeres `rows` heißt
    ///   dagegen „nichts Sichtbares" — zwei verschiedene Dinge, wie bei
    ///   `idsMissingExifCheck`.
    func loadGeoScanRows() -> GeoIndexSnapshot? {
        var snapshot: GeoIndexSnapshot?

        readQueue.sync {
            guard let db = readDB else { return }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, Self.geoScanSQL, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("Geo-Scan: Abfrage konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            defer { sqlite3_finalize(stmt) }

            var rows: [GeoScanRow] = []
            rows.reserveCapacity(100_000)
            var unparsable = 0

            while sqlite3_step(stmt) == SQLITE_ROW {
                // Unlesbare Zeitstempel werden gezählt, nicht in SQL weggefiltert —
                // sonst fehlten sie später kommentarlos in jeder Bilanz.
                guard sqlite3_column_type(stmt, 1) != SQLITE_NULL else {
                    unparsable += 1
                    continue
                }
                rows.append(GeoScanRow(
                    id: columnText(stmt, 0),
                    timestamp: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 1))),
                    latitude: columnOptionalDouble(stmt, 2),
                    longitude: columnOptionalDouble(stmt, 3)
                ))
            }

            snapshot = GeoIndexSnapshot(rows: rows, unparsableTimestampCount: unparsable)
        }

        return snapshot
    }

    /// Der Abfrageplan des Geo-Scans.
    ///
    /// Bewusst `internal`: `GeoIndexScanTests` weist damit nach, dass
    /// `idx_grid_geo_scan` tatsächlich benutzt wird. Eine Abweichung zwischen der
    /// `WHERE`-Bedingung der Abfrage und der des partiellen Index ist sonst völlig
    /// lautlos — die Ergebnisse blieben richtig, nur würde jeder Scan über die volle
    /// Tabelle laufen. Dieselbe Begründung wie bei `exifV8BackfillKey`.
    func geoScanQueryPlan() -> [String] {
        var plan: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(Self.geoScanSQL)", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                plan.append(columnText(stmt, 3))
            }
        }
        return plan
    }

    /// Liefert die IDs aller sichtbaren Waisen ohne GPS, die laut `ScreenshotDetector`
    /// Bildschirmfotos oder Bildschirmaufnahmen sind.
    ///
    /// Eigene Abfrage statt Spalten in `geoScanSQL`: So bleibt `idx_grid_geo_scan`
    /// für den Hauptscan über 155 000 Zeilen ein reiner Covering-Index.
    func loadGeoScreenshotIds() -> Set<String> {
        var ids: Set<String> = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT id, originalFileName, cameraMake, cameraModel, fileSizeInByte
                FROM grid_assets
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0
                  AND exifCheckedAt IS NOT NULL
                  AND latitude IS NULL AND longitude IS NULL
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = columnText(stmt, 0)
                let fileName = columnText(stmt, 1)
                let make = columnOptionalText(stmt, 2)
                let model = columnOptionalText(stmt, 3)
                let size = columnOptionalInt(stmt, 4)
                if ScreenshotDetector.isGeoScreenshotOrRecording(
                    originalFileName: fileName,
                    cameraMake: make,
                    cameraModel: model,
                    fileSizeInByte: size
                ) {
                    ids.insert(id)
                }
            }
        }
        return ids
    }

    /// Lädt alle sichtbaren Aufnahmen mit Koordinaten inklusive Stadt und Land für
    /// die Auswahl bekannter Foto-Orte beim Bulk-Geotagging.
    func loadKnownLocationRows() -> [GeoKnownLocationRow] {
        var rows: [GeoKnownLocationRow] = []
        readQueue.sync {
            guard let db = readDB else { return }
            let sql = """
                SELECT id, CAST(strftime('%s', fileCreatedAt) AS INTEGER),
                       latitude, longitude, city, country
                FROM grid_assets NOT INDEXED
                WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
                  AND latitude IS NOT NULL AND longitude IS NOT NULL
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("Bekannte Orte: Abfrage konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            defer { sqlite3_finalize(stmt) }

            rows.reserveCapacity(64_000)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let timestamp: Date
                if sqlite3_column_type(stmt, 1) != SQLITE_NULL {
                    timestamp = Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 1)))
                } else {
                    timestamp = .distantPast
                }
                guard let latitude = columnOptionalDouble(stmt, 2),
                      let longitude = columnOptionalDouble(stmt, 3) else { continue }
                rows.append(GeoKnownLocationRow(
                    id: columnText(stmt, 0),
                    timestamp: timestamp,
                    latitude: latitude,
                    longitude: longitude,
                    city: columnOptionalText(stmt, 4),
                    country: columnOptionalText(stmt, 5)
                ))
            }
        }
        return rows
    }

    // MARK: - Etappen-Scan

    /// Die Projektion für die Albumvorschläge: sieben Spalten statt der 22 aus
    /// `selectColumns`.
    ///
    /// `NOT INDEXED` ist hier Pflicht, aus demselben Grund wie bei `dateScanSQL`:
    /// Ohne den Hinweis wählt SQLite `idx_grid_geo_scan`, weil dessen Prädikat von
    /// dieser `WHERE`-Bedingung impliziert wird. Der Index deckt aber `city` und
    /// `country` nicht ab — jede der 155 000 Zeilen kostete einen Rücksprung in die
    /// Tabelle. Für einen Scan, der ohnehin *alle* sichtbaren Zeilen liest, ist der
    /// glatte Tabellendurchlauf das Billigere.
    ///
    /// Kein `ORDER BY`: `TripSegmenter` sortiert selbst nach (Zeit, ID) — nach der
    /// ID, weil bei gleichem Zeitstempel sonst die Eingabereihenfolge über das
    /// Ergebnis entschiede. Diese Sortierung hier zusätzlich in SQL zu verlangen,
    /// hieße 155 000 Zeilen zweimal zu sortieren.
    ///
    /// `exifCheckedAt` wird mitgelesen statt in `WHERE` weggefiltert — nur so lässt
    /// sich die Lücke beziffern, statt sie zu verschweigen (siehe
    /// `TripIndexSnapshot.exifUncheckedCount`).
    private static let tripScanSQL = """
        SELECT id, CAST(strftime('%s', fileCreatedAt) AS INTEGER),
               latitude, longitude, city, country, exifCheckedAt
        FROM grid_assets NOT INDEXED
        WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0 AND isStackChild = 0
    """

    /// Lädt die sichtbaren Zeilen für die Etappenerkennung.
    ///
    /// - Parameter restrictedTo: Beschränkung auf ein bestehendes Album. Gefiltert
    ///   wird in Swift, nicht per `IN (…)`: ein Album mit 3 000 Fotos ergäbe 3 000
    ///   Platzhalter, und SQLite deckelt die Zahl der Parameter.
    /// - Returns: `nil`, wenn der Index nicht lesbar ist. Ein leeres `rows` heißt
    ///   dagegen „nichts Sichtbares" — zwei verschiedene Dinge, wie bei
    ///   `loadGeoScanRows`.
    func loadTripScanRows(restrictedTo ids: Set<String>? = nil) -> TripIndexSnapshot? {
        var snapshot: TripIndexSnapshot?

        readQueue.sync {
            guard let db = readDB else { return }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, Self.tripScanSQL, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("Etappen-Scan: Abfrage konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            defer { sqlite3_finalize(stmt) }

            var rows: [TripScanRow] = []
            rows.reserveCapacity(ids?.count ?? 100_000)
            var unparsable = 0
            var unchecked = 0

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = columnText(stmt, 0)
                if let ids, !ids.contains(id) { continue }

                guard sqlite3_column_type(stmt, 6) != SQLITE_NULL else {
                    unchecked += 1
                    continue
                }
                // Unlesbare Zeitstempel werden gezählt, nicht weggefiltert —
                // sonst fehlten sie später kommentarlos in jeder Bilanz.
                guard sqlite3_column_type(stmt, 1) != SQLITE_NULL else {
                    unparsable += 1
                    continue
                }

                rows.append(TripScanRow(
                    id: id,
                    timestamp: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 1))),
                    latitude: columnOptionalDouble(stmt, 2),
                    longitude: columnOptionalDouble(stmt, 3),
                    city: columnOptionalText(stmt, 4),
                    country: columnOptionalText(stmt, 5)
                ))
            }

            snapshot = TripIndexSnapshot(rows: rows,
                                         unparsableTimestampCount: unparsable,
                                         exifUncheckedCount: unchecked)
        }

        return snapshot
    }

    /// Der Abfrageplan des Etappen-Scans.
    ///
    /// Bewusst `internal`, aus demselben Grund wie `geoScanQueryPlan`: Griffe die
    /// Abfrage doch nach `idx_grid_geo_scan`, bliebe das Ergebnis richtig und nur
    /// die Laufzeit stiege — lautlos. `TripIndexScanTests` weist den glatten
    /// Tabellendurchlauf nach.
    func tripScanQueryPlan() -> [String] {
        var plan: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(Self.tripScanSQL)", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                plan.append(columnText(stmt, 3))
            }
        }
        return plan
    }

    // MARK: - Datums-Abgleich

    /// Die Projektion für den Datums-Abgleich.
    ///
    /// `NOT INDEXED` ist Pflicht, kein Zierrat: Ohne den Hinweis wählt SQLite
    /// `idx_grid_geo_scan`, weil dessen Prädikat (`exifCheckedAt IS NOT NULL`) von
    /// dieser `WHERE`-Bedingung impliziert wird. Das Ergebnis bliebe richtig, aber
    /// der Index deckt keine der sechs gelesenen Spalten ab — jede Zeile kostete
    /// einen Sprung in die Tabelle. Dieselbe Falle wie bei `dupeScanSQL`.
    ///
    /// `exifCheckedAt` wird mitgelesen statt in `WHERE` weggefiltert, weil die
    /// beiden Fälle auseinandergehalten werden müssen: „im Index, aber nie nach
    /// EXIF gefragt" ist eine Lücke, die der Nutzer über die EXIF-Reparatur
    /// schließen kann. „Gar nicht im Index" (Papierkorb, Archiv, ausgeblendet) ist
    /// keine. Ein gemeinsamer Filter machte aus beidem dasselbe.
    /// `latitude`/`longitude` dienen allein der Ortszeit-Prüfung: aus dem Längengrad
    /// wird der UTC-Versatz des Aufnahmeorts geschätzt, um zu sehen, ob ein
    /// vorgeschlagener Versatz Aufnahmen aus dem Tag in die Nacht schöbe.
    private static let dateScanSQL = """
        SELECT id, CAST(strftime('%s', fileCreatedAt) AS INTEGER),
               originalFileName, cameraMake, cameraModel, exifCheckedAt,
               latitude, longitude
        FROM grid_assets NOT INDEXED
        WHERE isTrashed = 0 AND isArchived = 0 AND isHidden = 0
    """

    /// Lädt alle sichtbaren Zeilen für den Datums-Abgleich.
    ///
    /// Liefert eine Zuordnung nach ID statt einer Liste: der Album-Gruppierer kennt
    /// die Mitgliedschaft als Menge von IDs und schlägt darin nach.
    ///
    /// - Returns: `nil`, wenn der Index nicht lesbar ist. Ein leeres Ergebnis heißt
    ///   dagegen „nichts Sichtbares" — zwei verschiedene Dinge, wie bei
    ///   `loadGeoScanRows`.
    func loadDateScanRows() -> DateIndexSnapshot? {
        var snapshot: DateIndexSnapshot?

        readQueue.sync {
            guard let db = readDB else { return }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, Self.dateScanSQL, -1, &stmt, nil) == SQLITE_OK else {
                AppLogger.app.error("Datums-Scan: Abfrage konnte nicht vorbereitet werden: \(String(cString: sqlite3_errmsg(db)))")
                return
            }
            defer { sqlite3_finalize(stmt) }

            var rows: [String: DateScanRow] = [:]
            rows.reserveCapacity(100_000)
            var unknown: Set<String> = []

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = columnText(stmt, 0)

                // Ohne exifCheckedAt ist die Kameraangabe nicht aussagekräftig — die
                // Zeile wird gezählt, nicht beurteilt.
                guard sqlite3_column_type(stmt, 5) != SQLITE_NULL else {
                    unknown.insert(id)
                    continue
                }
                // Unlesbare Zeitstempel ebenso: sie sind der Gegenstand des
                // Werkzeugs, aber ohne Zahl lässt sich nichts über sie sagen.
                guard sqlite3_column_type(stmt, 1) != SQLITE_NULL else {
                    unknown.insert(id)
                    continue
                }

                rows[id] = DateScanRow(
                    id: id,
                    timestamp: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 1))),
                    originalFileName: columnText(stmt, 2),
                    cameraMake: columnOptionalText(stmt, 3),
                    cameraModel: columnOptionalText(stmt, 4),
                    latitude: columnOptionalDouble(stmt, 6),
                    longitude: columnOptionalDouble(stmt, 7)
                )
            }

            snapshot = DateIndexSnapshot(rowsById: rows, unknownExifIds: unknown)
        }

        return snapshot
    }

    /// Der Abfrageplan des Datums-Scans.
    ///
    /// Bewusst `internal`: `DateIndexScanTests` weist damit nach, dass der Scan
    /// tatsächlich über die Tabelle läuft. Eine stillschweigende Indexwahl bliebe
    /// sonst lautlos — die Ergebnisse blieben richtig, nur würde jeder Durchlauf um
    /// Größenordnungen langsamer.
    func dateScanQueryPlan() -> [String] {
        var plan: [String] = []
        readQueue.sync {
            guard let db = readDB else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(Self.dateScanSQL)", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                plan.append(columnText(stmt, 3))
            }
        }
        return plan
    }
}
