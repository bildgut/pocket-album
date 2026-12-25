import Foundation
import Photos
import SwiftData

enum ApplePhotosSyncError: LocalizedError {
    case authorizationDenied
    case exportFailed(String)
    case uploadFailed(String)

    var errorDescription: String? {
        switch self {
        case .authorizationDenied:
            return "Apple Photos access is denied."
        case .exportFailed(let reason):
            return "Failed to export from Photos: \(reason)"
        case .uploadFailed(let reason):
            return "Failed to upload exported file: \(reason)"
        }
    }
}

enum ApplePhotosSyncPreviewStatus: String, Sendable {
    case new
    case retry
}

struct ApplePhotosSyncPreviewItem: Identifiable, Hashable, Sendable {
    var id: String { localIdentifier }

    let localIdentifier: String
    let originalFilename: String
    let creationDate: Date?
    let modificationDate: Date?
    let mediaType: PHAssetMediaType
    let isLivePhoto: Bool
    let duration: TimeInterval
    let status: ApplePhotosSyncPreviewStatus
    let lastError: String?
    var isScreenshot: Bool = false
    var isFavorite: Bool = false
    var fileSize: Int64? = nil
    var burstIdentifier: String? = nil
}

struct ApplePhotosSyncPlan: Sendable {
    let items: [ApplePhotosSyncPreviewItem]
    let retryCount: Int
    let skippedByMappingCount: Int
    let alreadyPresentCount: Int
    let windowAssetCount: Int
    let scannedCount: Int
    let usedSinceLastSync: Bool
    let recentDays: Int?
    /// Gesetzt wenn der erste Lauf (kein lastSuccessfulSyncAt) auf ein
    /// begrenztes Fenster statt eines Voll-Scans der Mediathek fiel.
    let firstRunWindowDays: Int?
    let lastSuccessfulSyncAt: Date?
    /// Gesamtzahl dauerhaft ignorierter Assets (nicht nur im aktuellen Fenster) —
    /// der Dialog braucht sie, um das Ignorieren rücknehmbar zu machen.
    let ignoredCount: Int
}

/// Ein ignoriertes Asset in der Form, die die UI zum Anzeigen und Zurücknehmen braucht.
struct ApplePhotosIgnoredEntry: Identifiable, Hashable, Sendable {
    var id: String { localIdentifier }

    let localIdentifier: String
    let originalFilename: String
    let creationDate: Date?
    let ignoredAt: Date
    let reason: ApplePhotosIgnoreReason
}

/// Entscheidet, was mit einem Apple-Photos-Asset angesichts seines Mapping-Zustands passiert.
/// `PHAsset.modificationDate` ist verrauscht (Favorit, Album-Zuordnung, Bildanalyse bumpen es
/// ohne Pixel-Änderung) — ein neueres Datum allein rechtfertigt keinen Re-Upload.
enum ApplePhotosReuploadDecision: Equatable, Sendable {
    /// Kein Mapping bzw. echter neuer Edit — hochladen.
    case upload
    /// Mapping ist aktuell — nichts zu tun.
    case skip
    /// modificationDate wurde ohne Inhaltsänderung gebumpt — nur den
    /// gespeicherten Zeitstempel (und ggf. die Dateigröße) fortschreiben.
    case reseed

    static func decide(
        hasMapping: Bool,
        lastKnownModificationDate: Date?,
        assetModificationDate: Date,
        hasEditedResource: Bool,
        lastUploadedFileSize: Int64?,
        currentFileSize: Int64?
    ) -> ApplePhotosReuploadDecision {
        guard hasMapping else { return .upload }
        // Legacy-Mapping ohne Zeitstempel: einmal seeden statt re-uploaden.
        guard let known = lastKnownModificationDate else { return .reseed }
        guard assetModificationDate > known else { return .skip }
        // Kein Edit-Artefakt vorhanden → reiner Metadaten-Bump.
        guard hasEditedResource else { return .reseed }
        // Edit vorhanden, aber Dateigröße unverändert → dieser Edit wurde bereits hochgeladen.
        if let stored = lastUploadedFileSize, let current = currentFileSize, stored == current { return .reseed }
        return .upload
    }
}

/// Prüft die Bedingungen für den automatischen Hintergrund-Sync („Auto-Pilot"):
/// Pausiert auf Wunsch im Energiesparmodus oder auf teuren/eingeschränkten Verbindungen
/// (z. B. persönlicher Hotspot unterwegs).
enum ApplePhotosAutoPilotGate {
    static let pauseOnLowPowerKey = "applePhotosAutoSyncPauseOnLowPower"
    static let pauseOnHotspotKey = "applePhotosAutoSyncPauseOnHotspot"

    static func darfStarten(
        defaults: UserDefaults = AppEnvironment.defaults,
        istEnergiesparmodus: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        istTeureVerbindung: Bool = false
    ) -> (erlaubt: Bool, grund: String?) {
        let pauseLowPower = (defaults.object(forKey: pauseOnLowPowerKey) as? Bool) ?? true
        if pauseLowPower && istEnergiesparmodus {
            return (false, "Pausiert im Energiesparmodus")
        }
        let pauseHotspot = (defaults.object(forKey: pauseOnHotspotKey) as? Bool) ?? true
        if pauseHotspot && istTeureVerbindung {
            return (false, "Pausiert auf Hotspot / teurer Verbindung")
        }
        return (true, nil)
    }
}

/// Manual sync of Apple Photos assets into Immich uploads.
@MainActor
final class ApplePhotosSyncManager {
    static let excludeScreenshotsKey = "applePhotosExcludeScreenshots"

    let modelContext: ModelContext
    let uploadManager: UploadManager
    let apiClient: ImmichAPIClient
    /// Small overlap between incremental runs so we do not miss assets around
    /// the previous sync boundary because of timestamp jitter or slow writes.
    let deltaSafetyBuffer: TimeInterval = 10 * 60
    let maxPerAssetAttempts = 3
    let perAssetRetryDelays: [TimeInterval] = [5, 30, 120]

    /// Gesetzt von `halteAn()`: Der Lauf nimmt kein weiteres Foto auf, lässt die bis
    /// zu drei laufenden fertig werden und endet dann regulär — samt Löschphase.
    var anhaltenAngefordert = false

    /// Gesetzt von `brecheAb()`: wie Anhalten, aber die laufenden Übertragungen werden
    /// sofort abgebrochen statt abgewartet.
    var abbruchAngefordert = false

    /// Kurzlebiger Cache für den lokalen Dateinamen-Index, damit Zeitraum-Wechsel im
    /// Vorschau-Fenster und das anschließende „Sichern" nicht jedes Mal erneut 112 000+
    /// Datensätze einlesen müssen.
    var cachedFilenameIndex: (builtAt: Date, index: [String: [(id: String, createdAt: String)]])?

    static let isoFullFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let isoBasicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    var vormerkung: ApplePhotosVerwerfVormerkung {
        ApplePhotosVerwerfVormerkung(defaults: AppEnvironment.defaults)
    }

    struct ApplePhotoCandidate {
        let asset: PHAsset
        let localIdentifier: String
        let originalFilename: String
        let modificationDate: Date?
        let creationDate: Date?
        let isRetry: Bool
        let lastError: String?
        let hasMapping: Bool
        let resourceFileSize: Int64?
    }

    /// Metadaten-Bump ohne Inhaltsänderung: Mapping-Zeitstempel wird nur fortgeschrieben.
    struct ReseedInfo: Sendable {
        let localIdentifier: String
        let modificationDate: Date
        let fileSize: Int64?
    }

    enum ApplePhotoProcessResult {
        case skippedMappingSeeded
        case alreadyPresent(String)
        case uploaded(String)
        case failed(String)
        /// Vom Nutzer abgebrochen — weder Erfolg noch Fehlschlag, nichts wird vermerkt.
        case abgebrochen
    }

    /// Lightweight Sendable snapshot of a mapping — safe to pass into background closures.
    struct MappingSnapshot: Sendable {
        let lastKnownModificationDate: Date?
        let lastUploadedFileSize: Int64?
    }

    struct CandidateLoadResult: Sendable {
        let candidates: [ApplePhotoCandidate]
        let totalWindowAssets: Int
        let skippedByMappingCount: Int
        /// Getrennt von `skippedByMappingCount`: das sind bewusst ignorierte Assets,
        /// die der Dialog separat ausweisen und zurücknehmen können muss.
        let ignoredCount: Int
        let reseeds: [ReseedInfo]
    }

    init(modelContext: ModelContext, uploadManager: UploadManager, apiClient: ImmichAPIClient) {
        self.modelContext = modelContext
        self.uploadManager = uploadManager
        self.apiClient = apiClient
        recoverStaleRunningStateIfNeeded()
    }

    /// - Parameters:
    ///   - callerFile/callerLine: füllen sich automatisch mit der Aufrufstelle und
    ///     landen im Log. Die Sync-Trigger sind im Unified Log `<private>`, und ein
    ///     Scan der Mediathek lief schon einmal ohne auffindbaren Auslöser — ohne
    ///     diese Herkunft ist so etwas nachträglich nicht mehr zuzuordnen.
    func syncNow(
        forceFullSync: Bool = false,
        recentDays: Int? = nil,
        callerFile: String = #fileID,
        callerLine: Int = #line
    ) async {
        // Ein Tages-Fenster deckt nicht zwingend alles seit dem letzten Sync ab —
        // die Baseline darf dann nicht fortgeschrieben werden, sonst gehen Fotos verloren.
        _ = await runSync(
            forceFullSync: forceFullSync,
            recentDays: recentDays,
            selectedLocalIdentifiers: nil,
            advanceBaseline: recentDays == nil,
            origin: "\(callerFile):\(callerLine)"
        )
    }

    /// - Parameter advanceBaseline: nur `true` wenn die zugrundeliegende Vorschau
    ///   den kompletten Zeitraum seit dem letzten Sync abdeckte ("Seit letztem Sync").
    /// - Parameter verwerfen: wird vorgemerkt (`ApplePhotosVerwerfVormerkung`) und
    ///   zusammen mit noch ausstehenden Verworfenen früherer, unterbrochener Läufe
    ///   am Laufende gelöscht. Nur dieser Weg holt Vorgemerktes nach — ein stiller
    ///   Hintergrund-Sync soll keine Löschrückfrage von macOS auslösen.
    @discardableResult
    func syncSelected(
        localIdentifiers: Set<String>,
        advanceBaseline: Bool = false,
        verwerfen: [ApplePhotoVerwerfKandidat] = [],
        callerFile: String = #fileID,
        callerLine: Int = #line
    ) async -> ApplePhotosLaufErgebnis? {
        // Alles verworfen ist ein gültiger Lauf: nichts hochzuladen, nur zu löschen.
        guard !localIdentifiers.isEmpty || !verwerfen.isEmpty else { return nil }
        vormerkung.merke(verwerfen)
        return await runSync(
            forceFullSync: false,
            recentDays: nil,
            selectedLocalIdentifiers: localIdentifiers,
            advanceBaseline: advanceBaseline,
            verwerfen: vormerkung.ausstehend(),
            origin: "\(callerFile):\(callerLine)"
        )
    }

    /// Hält den laufenden Lauf nach den gerade übertragenen Fotos an. Was bis dahin
    /// gesichert ist, bleibt gesichert; „Seit letztem Sync" rückt nicht vor, der Rest
    /// erscheint also beim nächsten Prüfen wieder.
    func halteAn() {
        guard fetchOrCreateState().isRunning, !anhaltenAngefordert else { return }
        anhaltenAngefordert = true
        AppLogger.upload.info("AppleSync: Anhalten angefordert")
    }

    /// Bricht den laufenden Lauf sofort ab: Die gerade übertragenen Fotos (auch ein
    /// hängendes Video) werden verworfen und erscheinen beim nächsten Prüfen wieder.
    /// Was bis dahin fertig gesichert ist, bleibt gesichert und kommt wie bei
    /// `halteAn()` in die Löschphase.
    func brecheAb() {
        guard fetchOrCreateState().isRunning else { return }
        anhaltenAngefordert = true
        abbruchAngefordert = true
        AppLogger.upload.info("AppleSync: Abbruch angefordert")
        uploadManager.cancelApplePhotoUploads()
    }

    func previewSync(
        recentDays: Int? = nil,
        sinceLastSync: Bool = true,
        callerFile: String = #fileID,
        callerLine: Int = #line
    ) async throws -> ApplePhotosSyncPlan {
        // Eine Vorschau scannt das komplette Fenster der Mediathek — teuer genug,
        // um im Log zu sehen, wer sie angefordert hat.
        AppLogger.upload.info("AppleSync: Vorschau angefordert aus \(callerFile):\(callerLine) (recentDays=\(recentDays.map(String.init) ?? "—"), sinceLastSync=\(sinceLastSync))")
        let authorized = await ensurePhotoAuthorization()
        guard authorized else { throw ApplePhotosSyncError.authorizationDenied }

        let state = fetchOrCreateState()
        // Erster Lauf: kein Voll-Scan der Mediathek in der Vorschau — der friert die UI
        // bei großen Bibliotheken ein. Stattdessen begrenztes Fenster; das komplette
        // Erst-Backup läuft über "Vollständig syncen".
        let firstRunWindowDays: Int? =
            (sinceLastSync && recentDays == nil && state.lastSuccessfulSyncAt == nil)
            ? Self.firstRunWindowDays : nil
        let (candidateLoadResult, _) = await loadCandidates(
            forceFullSync: false,
            lastSuccessfulSyncAt: sinceLastSync ? state.lastSuccessfulSyncAt : nil,
            recentDays: recentDays ?? firstRunWindowDays
        )
        let retryCandidates = loadFailureCandidates(now: Date(), onlyDue: false, deleteMissing: false)

        return await buildPlan(
            candidateLoadResult: candidateLoadResult,
            retryCandidates: retryCandidates,
            usedSinceLastSync: sinceLastSync && recentDays == nil,
            recentDays: recentDays,
            firstRunWindowDays: firstRunWindowDays
        )
    }

    /// Vorschau für eine explizit vorgegebene Menge an `localIdentifier`s statt eines
    /// Datumsfensters — z.B. für Apples eigenes "Zuletzt importiert"-Smart-Album, das
    /// nach Import-/Hinzufügedatum filtert statt nach `creationDate`/EXIF.
    func previewSync(
        localIdentifiers: Set<String>,
        callerFile: String = #fileID,
        callerLine: Int = #line
    ) async throws -> ApplePhotosSyncPlan {
        AppLogger.upload.info("AppleSync: Vorschau (feste Auswahl) angefordert aus \(callerFile):\(callerLine), \(localIdentifiers.count) Kandidat(en)")
        let authorized = await ensurePhotoAuthorization()
        guard authorized else { throw ApplePhotosSyncError.authorizationDenied }

        // Bewusst NICHT `loadCandidates(localIdentifiers:)`: das ist der Pfad für die
        // explizite Nutzerauswahl und überspringt absichtlich nichts, damit ein
        // handverlesenes Foto auch dann hochgeladen wird, wenn es schon gemappt ist.
        // Als Browsing-Filter gebraucht, blieben gerade gesicherte Fotos dadurch für
        // immer in der Liste stehen.
        let (candidateLoadResult, _) = await loadCandidates(
            forceFullSync: false,
            lastSuccessfulSyncAt: nil,
            recentDays: nil,
            restrictToLocalIdentifiers: localIdentifiers
        )
        let retryCandidates = loadFailureCandidates(now: Date(), onlyDue: false, deleteMissing: false)
            .filter { localIdentifiers.contains($0.localIdentifier) }

        return await buildPlan(
            candidateLoadResult: candidateLoadResult,
            retryCandidates: retryCandidates,
            usedSinceLastSync: false,
            recentDays: nil,
            firstRunWindowDays: nil
        )
    }

    /// Gemeinsame Tail-Logik beider `previewSync`-Varianten: Retry- und Fenster-Kandidaten
    /// zu einem `ApplePhotosSyncPlan` zusammenführen, dabei bereits serverseitig vorhandene
    /// (aber ungemappte) Assets über den lokalen Dateiname/Datum-Index herausfiltern.
    private func buildPlan(
        candidateLoadResult: CandidateLoadResult,
        retryCandidates: [ApplePhotoCandidate],
        usedSinceLastSync: Bool,
        recentDays: Int?,
        firstRunWindowDays: Int?
    ) async -> ApplePhotosSyncPlan {
        let retryIds = Set(retryCandidates.map(\.localIdentifier))
        // Der Index (Voll-Fetch aller CachedAssets) wird nur gebraucht, wenn es
        // ungemappte Kandidaten gibt — Retries und gemappte Edits umgehen den Filter.
        let localIndex = candidateLoadResult.candidates.contains(where: { !$0.hasMapping })
            ? await buildLocalFilenameIndex() : [:]

        var alreadyPresentCount = 0
        var items: [ApplePhotosSyncPreviewItem] = []
        var seenIds = Set<String>()

        for candidate in retryCandidates + candidateLoadResult.candidates {
            guard seenIds.insert(candidate.localIdentifier).inserted else { continue }
            // Gemappte Kandidaten sind echte Edits — die dürfen nicht als
            // "bereits vorhanden" wegfallen, nur ungemappte Neuzugänge.
            if candidate.isRetry == false,
               !candidate.hasMapping,
               let createdAt = candidate.creationDate,
               findInLocalIndex(localIndex, filename: candidate.originalFilename, localIdentifier: candidate.localIdentifier, createdAt: createdAt) != nil {
                alreadyPresentCount += 1
                continue
            }

            items.append(
                ApplePhotosSyncPreviewItem(
                    localIdentifier: candidate.localIdentifier,
                    originalFilename: candidate.originalFilename,
                    creationDate: candidate.creationDate,
                    modificationDate: candidate.modificationDate,
                    mediaType: candidate.asset.mediaType,
                    isLivePhoto: candidate.asset.mediaSubtypes.contains(.photoLive),
                    duration: candidate.asset.duration,
                    status: retryIds.contains(candidate.localIdentifier) ? .retry : .new,
                    lastError: candidate.lastError,
                    isScreenshot: candidate.asset.mediaSubtypes.contains(.photoScreenshot),
                    isFavorite: candidate.asset.isFavorite,
                    fileSize: candidate.resourceFileSize,
                    burstIdentifier: candidate.asset.burstIdentifier
                )
            )
        }

        let state = fetchOrCreateState()
        return ApplePhotosSyncPlan(
            items: items,
            retryCount: retryCandidates.count,
            skippedByMappingCount: candidateLoadResult.skippedByMappingCount,
            alreadyPresentCount: alreadyPresentCount,
            windowAssetCount: candidateLoadResult.totalWindowAssets,
            scannedCount: candidateLoadResult.candidates.count,
            usedSinceLastSync: usedSinceLastSync,
            recentDays: recentDays,
            firstRunWindowDays: firstRunWindowDays,
            lastSuccessfulSyncAt: state.lastSuccessfulSyncAt,
            ignoredCount: ignoredAssetCount()
        )
    }

    // MARK: - Ignorier-Liste

    /// IDs, die dauerhaft nicht mehr vorgeschlagen werden.
    func loadIgnoredIdentifiers() -> Set<String> {
        let ignored = (try? modelContext.fetch(FetchDescriptor<ApplePhotosIgnoredAsset>())) ?? []
        return Set(ignored.map(\.localIdentifier))
    }

    func ignoredAssetCount() -> Int {
        (try? modelContext.fetchCount(FetchDescriptor<ApplePhotosIgnoredAsset>())) ?? 0
    }

    /// Ignorierte Assets, neueste zuerst — für die Verwaltungsansicht im Dialog.
    ///
    /// Bewusst ohne `FetchDescriptor(sortBy:)`: Der sortierte Fetch lieferte in der
    /// laufenden App eine leere Liste, während `fetchCount` auf demselben Context
    /// korrekt zählte und die Zeile nachweislich im Store lag. Ein unsortierter
    /// Fetch plus Sortierung in Swift ist bei dieser Listengröße ohnehin gratis.
    func ignoredAssets() -> [ApplePhotosIgnoredEntry] {
        let ignored: [ApplePhotosIgnoredAsset]
        do {
            ignored = try modelContext.fetch(FetchDescriptor<ApplePhotosIgnoredAsset>())
        } catch {
            // Nicht schlucken: eine leere Liste sieht sonst aus wie "nichts ignoriert",
            // obwohl die Einträge existieren.
            AppLogger.upload.error("AppleSync: Laden der Ignorier-Liste fehlgeschlagen: \(error)")
            return []
        }
        return ignored.sorted { $0.ignoredAt > $1.ignoredAt }.map {
            ApplePhotosIgnoredEntry(
                localIdentifier: $0.localIdentifier,
                originalFilename: $0.originalFilename,
                creationDate: $0.creationDate,
                ignoredAt: $0.ignoredAt,
                reason: $0.reason
            )
        }
    }

    /// Markiert Assets als dauerhaft ignoriert. Ein vorhandener Retry-Eintrag wird
    /// mit entfernt, sonst käme das Asset über den Retry-Pfad zurück.
    func ignore(_ items: [ApplePhotosSyncPreviewItem], reason: ApplePhotosIgnoreReason) {
        guard !items.isEmpty else { return }
        let existing = loadIgnoredIdentifiers()
        var inserted = 0
        for item in items where !existing.contains(item.localIdentifier) {
            modelContext.insert(
                ApplePhotosIgnoredAsset(
                    localIdentifier: item.localIdentifier,
                    originalFilename: item.originalFilename,
                    creationDate: item.creationDate,
                    reason: reason
                )
            )
            removeFailure(localIdentifier: item.localIdentifier)
            inserted += 1
        }
        guard inserted > 0 else { return }
        saveState()
        AppLogger.upload.info("AppleSync: \(inserted) Asset(s) als ignoriert markiert (\(reason.rawValue))")
    }

    /// Nimmt das Ignorieren zurück — die Assets tauchen beim nächsten Scan wieder auf.
    func unignore(localIdentifiers: Set<String>) {
        guard !localIdentifiers.isEmpty else { return }
        let ignored = (try? modelContext.fetch(FetchDescriptor<ApplePhotosIgnoredAsset>())) ?? []
        var removed = 0
        for entry in ignored where localIdentifiers.contains(entry.localIdentifier) {
            modelContext.delete(entry)
            removed += 1
        }
        // Wer ein Foto zurückholt, will es nicht mehr gelöscht haben.
        vormerkung.entferne(localIdentifiers)
        guard removed > 0 else { return }
        saveState()
        AppLogger.upload.info("AppleSync: \(removed) Asset(s) wieder freigegeben")
    }

    func clearAllIgnored() {
        let ignored = (try? modelContext.fetch(FetchDescriptor<ApplePhotosIgnoredAsset>())) ?? []
        vormerkung.leere()
        guard !ignored.isEmpty else { return }
        for entry in ignored {
            modelContext.delete(entry)
        }
        saveState()
        AppLogger.upload.info("AppleSync: alle \(ignored.count) ignorierten Assets wieder freigegeben")
    }

    /// Fenster für den ersten Lauf und den Startup-Check, solange noch kein
    /// erfolgreicher Sync stattgefunden hat — verhindert Voll-Scans der Mediathek.
    static let firstRunWindowDays = 30

    /// Ob gerade ein Apple-Fotos-Lauf läuft. Während eines Laufs liefert
    /// `startupPendingIdentifiers()` bewusst `nil` — wer zählt, muss das unterscheiden.
    var isSyncRunning: Bool { fetchOrCreateState().isRunning }

    /// Leichtgewichtiger Check beim App-Start: zählt neue/geänderte Fotos seit dem
    /// letzten erfolgreichen Sync (Fallback: `firstRunWindowDays`), lädt nichts hoch.
    /// Bei noch unbestimmter Berechtigung wird sie einmal angefordert (Debug-Builds
    /// verlieren TCC-Grants nach Rebuilds — stilles Aufgeben ließe das Feature
    /// dauerhaft tot wirken); bei verweigerter Berechtigung passiert nichts.
    /// Nutzt exakt dieselbe Pipeline wie das Preview-Sheet, damit die im Prompt
    /// genannte Anzahl mit der anschließend angezeigten Vorschau übereinstimmt.
    /// Liefert die `localIdentifier` der Kandidaten; ob gefragt wird, entscheidet der
    /// Aufrufer mit `ApplePhotosStartupPromptMemory`.
    ///
    /// `nil` heißt „nicht zählbar" (Berechtigung fehlt/verweigert, Sync läuft bereits,
    /// oder die Vorschau ist fehlgeschlagen) — zu unterscheiden von einem echten Zählwert
    /// `0` ohne ausstehende Fotos. Ein Aufrufer, der `nil` wie `[]` behandelt, würde beim
    /// nächsten „zählbaren" Lauf jedes zuvor schon gemeldete Foto erneut melden, weil er
    /// das Gedächtnis mit einem falschen Nullstand überschreibt.
    func startupPendingIdentifiers() async -> Set<String>? {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .denied, .restricted:
            AppLogger.upload.info("AppleSync Startup-Check: Photos-Berechtigung verweigert — kein Prompt")
            return nil
        case .notDetermined:
            AppLogger.upload.info("AppleSync Startup-Check: Photos-Berechtigung unbestimmt — fordere an")
            guard await ensurePhotoAuthorization() else {
                AppLogger.upload.info("AppleSync Startup-Check: Berechtigung nicht erteilt — kein Prompt")
                return nil
            }
        default:
            break
        }

        let state = fetchOrCreateState()
        guard !state.isRunning else {
            AppLogger.upload.info("AppleSync Startup-Check: Sync läuft bereits — übersprungen")
            return nil
        }

        do {
            let plan = try await previewSync()
            AppLogger.upload.info("AppleSync Startup-Check: \(plan.items.count) neue/geänderte Fotos gefunden (Fenster: \(plan.firstRunWindowDays.map { "\($0) Tage (erster Lauf)" } ?? "seit letztem Sync"))")
            return Set(plan.items.map(\.localIdentifier))
        } catch {
            AppLogger.upload.warning("AppleSync Startup-Check fehlgeschlagen: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    /// Die Reihenfolge eines Laufs: erst die Wiederholungen, dann die übrigen Kandidaten,
    /// jede Kennung nur einmal.
    ///
    /// Bewusst **eine** Liste für **eine** Aufgabengruppe. Bis November 2026 liefen die
    /// Wiederholungen als eigene Runde vorweg, und die neuen Kandidaten begannen erst, wenn
    /// die letzte Wiederholung fertig war. Mit einem einzigen fehlgeschlagenen Video war
    /// das eine Runde mit genau einem Platz: In Korea stand „0 von 160 gesichert“
    /// minutenlang still, während ein Video allein mit 12 Mbit/s hochlief und sieben
    /// freie Plätze ungenutzt blieben. Vorne in der Liste starten Wiederholungen weiter
    /// zuerst — sie blockieren nur nicht mehr den Rest.
    nonisolated static func laufReihenfolge<Kandidat>(
        wiederholungen: [Kandidat],
        kandidaten: [Kandidat],
        id: (Kandidat) -> String
    ) -> [Kandidat] {
        var gesehen = Set<String>()
        return (wiederholungen + kandidaten).filter { gesehen.insert(id($0)).inserted }
    }

    /// Kleinste Dateien zuerst — damit unterwegs möglichst viele Fotos oben sind, bevor
    /// die Verbindung abreißt oder der Deckel zugeht.
    ///
    /// Vorher lief alles nach Aufnahmedatum, und ein großes Video hielt die Fotos
    /// dahinter auf. Nach Größe ergibt sich JPG/HEIC → RAW → Videos (kurze vor langen)
    /// von selbst. Die Größe kommt per KVC (`resourceFileSize`) und kann fehlen: Solche
    /// Dateien stehen am Ende, Fotos vor Videos. Gleich große behalten ihre bisherige
    /// Reihenfolge — `sorted` ist nicht stabil, deshalb der Index als letzter Schlüssel.
    nonisolated static func kleinsteZuerst<Kandidat>(
        _ liste: [Kandidat],
        groesse: (Kandidat) -> Int64?,
        istVideo: (Kandidat) -> Bool
    ) -> [Kandidat] {
        liste.enumerated()
            .sorted { links, rechts in
                let (a, b) = (groesse(links.element), groesse(rechts.element))
                switch (a, b) {
                case let (a?, b?) where a != b: return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil):
                    let (va, vb) = (istVideo(links.element), istVideo(rechts.element))
                    if va != vb { return !va }
                default: break
                }
                return links.offset < rechts.offset
            }
            .map(\.element)
    }
}
