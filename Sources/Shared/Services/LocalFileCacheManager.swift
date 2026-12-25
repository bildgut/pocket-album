import Foundation
import SwiftData
import os

/// Koordiniert laufende Downloads je `(assetId, fassung)`, damit parallele Anfragen
/// für dasselbe Asset keinen doppelten Transfer auslösen, ohne verschiedene
/// Assets zu serialisieren.
private actor DownloadFlightRegistry {
    static let shared = DownloadFlightRegistry()

    private struct Entry {
        let token: UUID
        let task: Task<String, Error>
    }

    private var inFlight: [String: Entry] = [:]

    func run(
        key: String,
        operation: @Sendable @escaping () async throws -> String
    ) async throws -> String {
        if let existing = inFlight[key] {
            return try await existing.task.value
        }
        let token = UUID()
        let task = Task {
            try await operation()
        }
        inFlight[key] = Entry(token: token, task: task)
        defer {
            if inFlight[key]?.token == token {
                inFlight.removeValue(forKey: key)
            }
        }
        return try await task.value
    }
}

/// Manages local caching of original asset files.
/// Files are stored under ~/Library/Application Support/ImmichMac/OriginalCache/YYYY-MM/assetId.ext
actor LocalFileCacheManager {

    // MARK: - Singleton

    static let shared = LocalFileCacheManager()

    /// Obergrenze je Datei für das Zeitfenster (`cacheDays`). Offline gepinnte Alben
    /// umgehen sie wie die Längengrenze — dort hat der Nutzer ausdrücklich gewählt.
    static let maxWindowFileBytes: Int64 = 500 * 1024 * 1024

    // MARK: - Cache Directory

    static let cacheDirectory: URL = legeCacheVerzeichnisAn(
        AppEnvironment.supportDirectory.appending(path: "OriginalCache", directoryHint: .isDirectory)
    )

    /// Legt das Verzeichnis an und nimmt es aus dem iCloud-/iTunes-Backup.
    ///
    /// Die Offline-Originale liegen unter Application Support (nicht Caches), damit
    /// iOS sie bei Platzmangel nicht still räumt — Application Support geht aber
    /// standardmäßig ins Backup. Gigabyte an Fotos, die ohnehin auf dem Server liegen,
    /// hätten dort das iCloud-Kontingent gefressen. Das Flag am Verzeichnis gilt für
    /// seinen ganzen Inhalt. Am Mac wirkt es auf Time Machine nicht, ist aber harmlos.
    @discardableResult
    nonisolated static func legeCacheVerzeichnisAn(_ dir: URL) -> URL {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var werte = URLResourceValues()
        werte.isExcludedFromBackup = true
        var ziel = dir
        do {
            try ziel.setResourceValues(werte)
        } catch {
            AppLogger.cache.error("OriginalCache nicht aus dem Backup genommen: \(error)")
        }
        return dir
    }

    // MARK: - Download (contextfrei)

    /// Prüft, ob für das Asset und die gewünschte Fassung bereits eine vollständige Datei im Cache liegt.
    /// Nur für Foto-Vorschauen: Ein fehlendes kleines Video durch das Original zu
    /// ersetzen, lüde womöglich Gigabytes, die der Nutzer mit „Klein“ abgewählt hat.
    nonisolated static func originalStattVorschau(fassung: OfflineFassung, fehler: Error) -> Bool {
        guard fassung == .vorschau, case APIError.httpError(404) = fehler else { return false }
        return true
    }

    nonisolated static func existingCachedPath(
        assetId: String,
        monthKey: String,
        fassung: OfflineFassung
    ) -> String? {
        guard !monthKey.isEmpty else { return nil }
        let dirURL = cacheDirectory.appending(path: monthKey, directoryHint: .isDirectory)
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: [.fileSizeKey]) else {
            return nil
        }
        for file in files {
            let name = file.lastPathComponent
            // Ein `.tmp` ist ein laufender oder abgebrochener Download, nie ein fertiges
            // Original — `OfflineFassung.aus` hielte `<id>.tmp` sonst dafür.
            guard file.pathExtension != "tmp",
                  OfflineFassung.gehoert(dateiname: name, zu: assetId) else { continue }
            let vorhandeneFassung = OfflineFassung.aus(pfad: name)
            if vorhandeneFassung == fassung || (fassung != .original && vorhandeneFassung == .original) {
                if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 {
                    return "\(monthKey)/\(name)"
                }
            }
        }
        return nil
    }

    /// Lädt das Original eines Assets in den Cache und liefert den **relativen** Pfad
    /// (`YYYY-MM/assetId.ext`) zurück. Berührt SwiftData nicht.
    ///
    /// Bewusst `nonisolated static`: Der ``OfflineDownloadManager`` lädt mehrere Dateien
    /// gleichzeitig. Läge die Funktion auf dem Actor, serialisierte der Actor sie wieder
    /// — und genau die Serialisierung soll weg. Ohne SwiftData-Objekte im Spiel ist der
    /// Aufruf auch nebenläufig unbedenklich: Jeder Lauf schreibt unter seinem eigenen
    /// Asset-Namen.
    nonisolated static func downloadOriginalToCache(
        assetId: String,
        monthKey: String,
        apiClient: ImmichAPIClient
    ) async throws -> String {
        if let existing = existingCachedPath(assetId: assetId, monthKey: monthKey, fassung: .original) {
            return existing
        }
        let flightKey = "\(assetId):\(OfflineFassung.original.rawValue)"
        return try await DownloadFlightRegistry.shared.run(key: flightKey) {
            if let existing = existingCachedPath(assetId: assetId, monthKey: monthKey, fassung: .original) {
                return existing
            }
            let dirURL = cacheDirectory.appending(path: monthKey, directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

            // Erst unter eindeutiger UUID-.tmp streamen (kein Puffern im Speicher, keine Temp-Kollision),
            // dann auf die echte Endung umbenennen — die steht erst in der Content-Disposition der Antwort.
            let tempDest = dirURL.appending(path: "\(assetId).\(UUID().uuidString).tmp")
            let filename: String
            do {
                filename = try await apiClient.downloadOriginalToFile(
                    assetId: assetId,
                    destinationURL: tempDest
                )
            } catch {
                // Ein abgebrochener Download ließ seine .tmp sonst für immer liegen.
                try? FileManager.default.removeItem(at: tempDest)
                throw error
            }

            let fileExt = (filename as NSString).pathExtension
            let finalName = fileExt.isEmpty ? assetId : "\(assetId).\(fileExt)"
            let finalURL = dirURL.appending(path: finalName)
            if tempDest.path != finalURL.path {
                // moveItem überschreibt nicht. Liegt am Ziel noch eine Datei — etwa weil ein
                // Store-Reset die localFilePath-Referenzen verloren hat, die Dateien im
                // OriginalCache aber überlebt haben — schlüge der Move sonst fehl.
                try? FileManager.default.removeItem(at: finalURL)
                try FileManager.default.moveItem(at: tempDest, to: finalURL)
            }
            removeTempFiles(for: assetId, fassung: .original, in: dirURL)

            return "\(monthKey)/\(finalName)"
        }
    }

    /// Lädt die gewünschte Fassung in den Offline-Speicher. Das Original geht den
    /// bisherigen Weg (`downloadOriginalToCache`), damit der Mac-Pfad Byte für Byte
    /// gleich bleibt. Die Fassung steht im Dateinamen, siehe ``OfflineFassung``.
    ///
    /// Transkodiert der Server ein Video nicht, liefert `video/playback` das Original —
    /// die Datei heißt trotzdem `.klein.mp4`: abspielbar, nur größer als geschätzt.
    nonisolated static func downloadToCache(
        assetId: String,
        monthKey: String,
        fassung: OfflineFassung,
        apiClient: ImmichAPIClient,
        metrik: (@Sendable (OfflineTransferMetrik) -> Void)? = nil
    ) async throws -> String {
        if let existing = existingCachedPath(assetId: assetId, monthKey: monthKey, fassung: fassung) {
            return existing
        }
        if fassung == .original {
            return try await downloadOriginalToCache(assetId: assetId, monthKey: monthKey, apiClient: apiClient)
        }
        let flightKey = "\(assetId):\(fassung.rawValue)"
        return try await DownloadFlightRegistry.shared.run(key: flightKey) {
            if let existing = existingCachedPath(assetId: assetId, monthKey: monthKey, fassung: fassung) {
                return existing
            }
            let dirURL = cacheDirectory.appending(path: monthKey, directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

            let tempDest = dirURL.appending(path: "\(assetId).\(UUID().uuidString).\(fassung.rawValue).tmp")
            let quelle = fassung == .vorschau
                ? apiClient.thumbnailURL(assetId: assetId, size: .preview)
                : apiClient.playbackURL(assetId: assetId)
            let contentType: String?
            do {
                contentType = try await apiClient.downloadToFile(url: quelle, destinationURL: tempDest, metrik: metrik)
            } catch {
                try? FileManager.default.removeItem(at: tempDest)
                // Ohne Vorschau am Server (404, etwa wenn er sie beim Import nicht erzeugen
                // konnte) das Original nehmen — es erfüllt jede kleinere Fassung
                // (``existingCachedPath``). Vier Favoriten fehlten sonst bei jedem Lauf
                // erneut (Gerätebefund 26.10.2026).
                if Self.originalStattVorschau(fassung: fassung, fehler: error) {
                    AppLogger.cache.info("Vorschau von \(assetId, privacy: .public) fehlt am Server (404) — lade Original")
                    return try await downloadOriginalToCache(assetId: assetId, monthKey: monthKey, apiClient: apiClient)
                }
                throw error
            }

            let endung = fassung == .klein ? "mp4" : OfflineFassung.endung(contentType: contentType)
            let finalName = fassung.dateiname(assetId: assetId, endung: endung)
            let finalURL = dirURL.appending(path: finalName)
            try? FileManager.default.removeItem(at: finalURL)
            try FileManager.default.moveItem(at: tempDest, to: finalURL)
            removeTempFiles(for: assetId, fassung: fassung, in: dirURL)
            return "\(monthKey)/\(finalName)"
        }
    }

    private nonisolated static func removeTempFiles(
        for assetId: String,
        fassung: OfflineFassung,
        in dirURL: URL
    ) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) else { return }
        for file in files
        where file.pathExtension == "tmp"
            && OfflineFassung.gehoert(dateiname: file.lastPathComponent, zu: assetId)
            && OfflineFassung.aus(pfad: file.lastPathComponent) == fassung {
            try? fm.removeItem(at: file)
        }
    }

    // MARK: - Public API

    /// Download the original file for an asset if it's within the cache window and not yet cached.
    ///
    /// Nimmt die **assetId**, nicht das `CachedAsset`, und den `ModelContainer`, nicht
    /// den `ModelContext`. Beides aus demselben Grund wie bei ``localFileURL(forPath:)``:
    /// Ein SwiftData-`@Model` ist nicht `Sendable`, und ein `ModelContext` ist nicht
    /// threadsicher — beides von außen hereinzureichen und **hier drinnen** zu lesen, zu
    /// schreiben und zu sichern war ein Zugriff auf einen fremden Kontext von einem
    /// anderen Executor aus. `SWIFT_VERSION: "5"` verdeckt das beim Übersetzen; im
    /// Swift-6-Modus ist es ein Fehler.
    ///
    /// Der Kontext entsteht deshalb **im Aktor**, genau wie in ``downloadPendingAssets``.
    /// Folge fürs Verhalten: Der Pfad wird jetzt in einem Hintergrundkontext gesichert
    /// statt im Kontext des Aufrufers — dieselbe Lage wie beim Hintergrunddurchlauf nach
    /// dem Sync, den es längst gibt.
    /// - Parameters:
    ///   - assetId: Die ID des Assets, das geladen werden soll.
    ///   - container: Der Store; der Kontext dazu entsteht hier drinnen.
    ///   - apiClient: The API client for fetching the file.
    ///   - cacheDays: Number of days to cache (0 = disabled).
    func downloadIfNeeded(
        assetId: String,
        container: ModelContainer,
        apiClient: ImmichAPIClient,
        cacheDays: Int,
        forceBypassWindow: Bool = false
    ) async {
        // Vor dem Kontext geprüft: Ist der Cache aus, soll auch kein Fetch laufen.
        guard forceBypassWindow || cacheDays > 0 else { return }

        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        var descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.assetId == assetId }
        )
        descriptor.fetchLimit = 1
        guard let asset = try? bgContext.fetch(descriptor).first else { return }

        guard !asset.isTrashed, asset.localFilePath == nil else { return }
        guard forceBypassWindow || isWithinWindow(createdDate: asset.createdDate, cacheDays: cacheDays) else { return }
        if !forceBypassWindow && asset.isVideo,
           let durationStr = asset.duration,
           let durationSecs = parseDurationSeconds(durationStr),
           durationSecs > 300 {
            AppLogger.cache.debug("LocalFileCacheManager: skipping long video \(asset.assetId) (\(durationSecs)s)")
            return
        }
        if !forceBypassWindow, let bytes = asset.fileSizeInByte, Int64(bytes) > Self.maxWindowFileBytes {
            AppLogger.cache.debug("LocalFileCacheManager: skipping large file \(asset.assetId) (\(bytes) bytes)")
            return
        }

        let targetAssetId = asset.assetId
        let targetMonthKey = asset.monthKey
        AppLogger.cache.debug("LocalFileCacheManager: downloading \(targetAssetId)")

        do {
            // Scheitert der Download oder das Umbenennen, darf kein localFilePath gesetzt
            // werden: der Guard oben würde ihn sonst nie wiederholen.
            let relativePath = try await Self.downloadOriginalToCache(
                assetId: targetAssetId,
                monthKey: targetMonthKey,
                apiClient: apiClient
            )

            // Zustand nach dem `await` im frischen Kontext neu prüfen (Actor-Reentrancy-Schutz):
            // Das Asset könnte während des Downloads gelöscht, geleert oder bereits gepflegt worden sein.
            let freshContext = ModelContext(container)
            freshContext.autosaveEnabled = false
            var freshDescriptor = FetchDescriptor<CachedAsset>(
                predicate: #Predicate<CachedAsset> { $0.assetId == targetAssetId }
            )
            freshDescriptor.fetchLimit = 1
            guard let freshAsset = try? freshContext.fetch(freshDescriptor).first, !freshAsset.isTrashed else {
                let pinned = OfflinePinStore.allPinnedAssetIds(in: freshContext)
                if !pinned.contains(targetAssetId) {
                    removeFileForAssetId(targetAssetId)
                }
                return
            }

            if freshAsset.localFilePath == nil {
                freshAsset.localFilePath = relativePath
                try? freshContext.save()
                AppLogger.cache.info("LocalFileCacheManager: cached \(targetAssetId) → \(relativePath)")
            }
        } catch {
            AppLogger.cache.error("LocalFileCacheManager: download failed for \(targetAssetId): \(error)")
        }
    }

    private static let isoStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private static func isoString(from date: Date) -> String {
        isoStyle.format(date)
    }

    /// Download all pending assets within the cache window (background pass after sync).
    func downloadPendingAssets(
        container: ModelContainer,
        apiClient: ImmichAPIClient,
        cacheDays: Int
    ) async {
        guard cacheDays > 0 else { return }

        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        let cutoff = Calendar.current.date(byAdding: .day, value: -cacheDays, to: Date()) ?? Date()
        let cutoffStr = Self.isoString(from: cutoff)

        let descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> {
                $0.isTrashed == false &&
                $0.localFilePath == nil &&
                $0.fileCreatedAt >= cutoffStr
            },
            sortBy: [SortDescriptor(\.fileCreatedAt, order: .reverse)]
        )

        guard let pending = try? bgContext.fetch(descriptor), !pending.isEmpty else { return }
        let pendingIds = pending.map(\.assetId)

        AppLogger.cache.info("LocalFileCacheManager: \(pendingIds.count) assets to download in background")

        for assetId in pendingIds {
            guard !Task.isCancelled else { break }
            await downloadIfNeeded(
                assetId: assetId,
                container: container,
                apiClient: apiClient,
                cacheDays: cacheDays,
                forceBypassWindow: false
            )
            // Small pause between downloads to stay low-priority
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Evict files for given asset IDs and clear `localFilePath` in SwiftData.
    func evict(ids: [String], container: ModelContainer) async {
        guard !ids.isEmpty else { return }
        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        for id in ids {
            removeFileForAssetId(id)
        }
        for cached in OfflineDownloadManager.fetchCachedAssets(ids: ids, in: bgContext) {
            cached.localFilePath = nil
        }
        try? bgContext.save()
        AppLogger.cache.info("LocalFileCacheManager: evicted \(ids.count) assets")
    }

    /// Remove files for all expired or trashed assets (safety net, runs after every sync).
    func evictExpired(container: ModelContainer, cacheDays: Int) async {
        Self.removeStaleTempFiles()

        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        let cutoff = Calendar.current.date(byAdding: .day, value: -cacheDays, to: Date()) ?? Date()
        let cutoffStr = Self.isoString(from: cutoff)

        // Alle Asset-IDs, die ein Offline-Vermerk hält — Alben und Smart Alben gemeinsam.
        // Sie dürfen nie weggeräumt werden, auch nicht außerhalb des Zeitfensters, sonst
        // lüde der OfflineDownloadManager sie in jedem 15-Minuten-Zyklus neu.
        let pinnedAssetIds = OfflinePinStore.allPinnedAssetIds(in: bgContext)

        // Evict trashed assets with local files (offline-pinned assets are NOT trashed,
        // so this loop is safe — but guard anyway for correctness).
        let trashedDescriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.isTrashed == true && $0.localFilePath != nil }
        )
        if let trashed = try? bgContext.fetch(trashedDescriptor) {
            for asset in trashed {
                guard !pinnedAssetIds.contains(asset.assetId) else { continue }
                if let path = asset.localFilePath {
                    let fileURL = Self.cacheDirectory.appending(path: path)
                    try? FileManager.default.removeItem(at: fileURL)
                    asset.localFilePath = nil
                }
            }
        }

        // Evict assets older than the cache window — but never offline-pinned assets.
        if cacheDays > 0 {
            let expiredDescriptor = FetchDescriptor<CachedAsset>(
                predicate: #Predicate<CachedAsset> { $0.localFilePath != nil && $0.fileCreatedAt < cutoffStr }
            )
            if let expired = try? bgContext.fetch(expiredDescriptor) {
                var evictedCount = 0
                for asset in expired {
                    // Skip assets that belong to an offline album — they must stay on disk.
                    guard !pinnedAssetIds.contains(asset.assetId) else { continue }
                    if let path = asset.localFilePath {
                        let fileURL = Self.cacheDirectory.appending(path: path)
                        try? FileManager.default.removeItem(at: fileURL)
                        asset.localFilePath = nil
                        evictedCount += 1
                    }
                }
                if evictedCount > 0 {
                    AppLogger.cache.info("LocalFileCacheManager: evicted \(evictedCount) expired assets (\(expired.count - evictedCount) offline-pinned assets kept)")
                }
            }
        }

        try? bgContext.save()
        // Clean up empty month directories
        cleanEmptyDirectories()
    }

    /// Löscht Originale, die kein Offline-Vermerk mehr hält und die außerhalb des
    /// Zeitfensters liegen.
    ///
    /// Das ist der Weg, den das Entpinnen geht. Vorher setzte das Abschalten nur ein Flag
    /// und ließ die Dateien liegen — bei einem Album mit ein paar tausend Fotos also
    /// zweistellige Gigabyte, obwohl die Oberfläche „Fotos werden nicht mehr lokal
    /// vorgehalten" versprach.
    ///
    /// Das Zeitfenster bleibt maßgeblich: Ein entpinntes Album, dessen Fotos von letzter
    /// Woche sind, behält sie — dafür sorgt der normale Fenster-Cache, und ein Löschen
    /// wäre nur ein späteres Neuladen.
    /// - Returns: Anzahl der gelöschten Dateien.
    @discardableResult
    func evictUnpinned(container: ModelContainer, cacheDays: Int) async -> Int {
        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        let pinnedAssetIds = OfflinePinStore.allPinnedAssetIds(in: bgContext)

        let descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.localFilePath != nil }
        )
        guard let cached = try? bgContext.fetch(descriptor) else { return 0 }

        var evicted = 0
        for asset in cached {
            guard !pinnedAssetIds.contains(asset.assetId) else { continue }
            guard !isWithinWindow(asset: asset, cacheDays: cacheDays) else { continue }
            if let path = asset.localFilePath {
                try? FileManager.default.removeItem(at: Self.cacheDirectory.appending(path: path))
                asset.localFilePath = nil
                evicted += 1
            }
        }

        if evicted > 0 {
            try? bgContext.save()
            cleanEmptyDirectories()
            AppLogger.cache.info("LocalFileCacheManager: \(evicted) nicht mehr gepinnte Originale gelöscht")
        }
        return evicted
    }

    /// Belegter Platz und Vollständigkeit eines Offline-Vermerks.
    ///
    /// Läuft über einen eigenen Hintergrund-Context, damit die Einstellungen die Zahlen
    /// nicht im View-Body berechnen.
    nonisolated static func status(
        forAssetIds ids: [String],
        container: ModelContainer
    ) -> (present: Int, expected: Int, bytes: Int64) {
        guard !ids.isEmpty else { return (0, 0, 0) }
        let context = ModelContext(container)
        let idSet = Set(ids)

        var present = 0
        var bytes: Int64 = 0
        // Ein Fetch über alle mit Datei, danach lokal filtern: `#Predicate` kann keine
        // Set-Mitgliedschaft über tausende IDs, und pro ID einzeln zu fetchen wären bei
        // einem großen Album ein paar tausend Abfragen.
        let descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.localFilePath != nil }
        )
        for asset in (try? context.fetch(descriptor)) ?? [] where idSet.contains(asset.assetId) {
            present += 1
            bytes += Int64(asset.fileSizeInByte ?? 0)
        }
        return (present, ids.count, bytes)
    }

    /// Wie ``status(forAssetIds:container:)``, aber mit den **Bytes auf dem Gerät**
    /// (Dateigröße, nicht `fileSizeInByte` vom Server — bei Vorschauen liegt das um
    /// den Faktor zehn daneben) und ohne Videos, die laut Wahl gar nicht geladen werden.
    /// Nur der iOS-Client ruft das; der Mac bleibt bei `status`.
    nonisolated static func statusAufPlatte(
        forAssetIds ids: [String],
        wahl: OfflineWahl?,
        container: ModelContainer
    ) -> (present: Int, expected: Int, bytes: Int64) {
        guard !ids.isEmpty else { return (0, 0, 0) }
        let context = ModelContext(container)
        let eindeutig = Array(Set(ids))
        var present = 0, ausgeschlossen = 0
        var bytes: Int64 = 0

        var start = 0
        while start < eindeutig.count {
            let teil = Set(eindeutig[start..<min(start + 500, eindeutig.count)])
            start += 500
            let descriptor = FetchDescriptor<CachedAsset>(predicate: #Predicate { teil.contains($0.assetId) })
            for asset in (try? context.fetch(descriptor)) ?? [] {
                let istVideo = asset.type == AssetType.video.rawValue
                if let wahl, wahl.ziel(istVideo: istVideo) == nil { ausgeschlossen += 1; continue }
                guard let url = localFileURL(forPath: asset.localFilePath) else { continue }
                present += 1
                let groesse = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                bytes += Int64(groesse)
            }
        }
        return (present, eindeutig.count - ausgeschlossen, bytes)
    }

    /// Liefert alle Asset-IDs zurück, deren Datei aktuell im lokalen Cache vorliegt.
    nonisolated static func allCachedAssetIds(container: ModelContainer) -> Set<String> {
        Set(allCachedAssetFiles(container: container).keys)
    }

    /// Asset-ID → lokale Originaldatei, nur für Dateien, die wirklich auf der Platte
    /// liegen. Das Raster braucht die Datei, nicht nur die ID: Offline rendert es
    /// daraus die Kachel, wenn Nukes Disk-Cache kein Thumbnail hat.
    nonisolated static func allCachedAssetFiles(container: ModelContainer) -> [String: URL] {
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.localFilePath != nil }
        )
        guard let list = try? context.fetch(descriptor) else { return [:] }
        var result: [String: URL] = [:]
        for asset in list {
            if let url = localFileURL(forPath: asset.localFilePath) {
                result[asset.assetId] = url
            }
        }
        return result
    }

    /// Clear the entire local file cache.
    func clearAll(container: ModelContainer) async {
        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        // Delete all files on disk
        try? FileManager.default.removeItem(at: Self.cacheDirectory)
        Self.legeCacheVerzeichnisAn(Self.cacheDirectory)

        // Clear all localFilePath references
        let descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.localFilePath != nil }
        )
        if let allCached = try? bgContext.fetch(descriptor) {
            for asset in allCached {
                asset.localFilePath = nil
            }
        }
        try? bgContext.save()
        AppLogger.cache.info("LocalFileCacheManager: cleared all local file cache")
    }

    /// Returns the URL for a locally cached file, if it exists on disk.
    ///
    /// Nimmt bewusst den **Pfad**, nicht das `CachedAsset`. Ein SwiftData-`@Model`
    /// ist nicht `Sendable` und an den `ModelContext` gebunden, in dem es geholt
    /// wurde — meist den des Main-Actors. Es über die Aktorgrenze zu reichen und
    /// eine Eigenschaft **hier drinnen** zu lesen war genau das: ein Zugriff auf
    /// den Main-Kontext von einem anderen Executor aus. `SWIFT_VERSION: "5"`
    /// verdeckt das beim Übersetzen; im Swift-6-Modus ist es ein Fehler. Der
    /// Aufrufer liest `localFilePath` jetzt auf seinem eigenen Aktor und gibt nur
    /// die Zeichenfolge weiter.
    ///
    /// `nonisolated`, weil hier nichts vom Zustand des Aktors gebraucht wird —
    /// es ist reine Dateisystemarbeit.
    nonisolated static func localFileURL(forPath path: String?) -> URL? {
        guard let path else { return nil }
        let url = cacheDirectory.appending(path: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Returns the total disk usage of the OriginalCache directory in bytes.
    nonisolated func totalDiskUsage() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: Self.cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            total += Int64(size)
        }
        return total
    }

    /// Estimated cache size based on `fileSizeInByte` from SwiftData for assets within the window.
    nonisolated func estimatedSize(assets: [CachedAsset], cacheDays: Int) -> Int64 {
        guard cacheDays > 0 else { return 0 }
        let cutoff = Calendar.current.date(byAdding: .day, value: -cacheDays, to: Date()) ?? Date()
        return assets
            .filter { ($0.createdDate ?? .distantPast) >= cutoff && !$0.isTrashed }
            .compactMap { $0.fileSizeInByte }
            .reduce(0) { $0 + Int64($1) }
    }

    /// Check if an asset's creation date falls within the cache window.
    nonisolated func isWithinWindow(asset: CachedAsset, cacheDays: Int) -> Bool {
        isWithinWindow(createdDate: asset.createdDate, cacheDays: cacheDays)
    }

    nonisolated func isWithinWindow(createdDate: Date?, cacheDays: Int) -> Bool {
        guard cacheDays > 0, let createdDate else { return false }
        let cutoff = Calendar.current.date(byAdding: .day, value: -cacheDays, to: Date()) ?? Date()
        return createdDate >= cutoff
    }

    /// Löscht verwaiste `.tmp`-Dateien abgebrochener Downloads. Auf sie verweist kein
    /// `localFilePath`, deshalb sah keine der übrigen Aufräumfunktionen sie je.
    /// Die Altersgrenze schützt Downloads, die gerade laufen: Eine .tmp, in die
    /// noch gestreamt wird, hat ein frisches Änderungsdatum.
    /// - Returns: Anzahl der gelöschten Dateien.
    @discardableResult
    nonisolated static func removeStaleTempFiles(
        in directory: URL = cacheDirectory,
        olderThan maxAge: TimeInterval = 3600,
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var removed = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "tmp" {
            let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modified) > maxAge else { continue }
            if (try? fm.removeItem(at: fileURL)) != nil { removed += 1 }
        }
        if removed > 0 {
            AppLogger.cache.info("LocalFileCacheManager: \(removed) verwaiste .tmp-Dateien gelöscht")
        }
        return removed
    }

    // MARK: - Private Helpers

    private func removeFileForAssetId(_ assetId: String) {
        // Search in all month subdirectories for a file starting with assetId
        let fm = FileManager.default
        guard let months = try? fm.contentsOfDirectory(at: Self.cacheDirectory, includingPropertiesForKeys: nil) else { return }
        for monthDir in months {
            guard (try? monthDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            guard let files = try? fm.contentsOfDirectory(at: monthDir, includingPropertiesForKeys: nil) else { continue }
            // Alle Fassungen: `a1.heic`, `a1.vorschau.jpg`, `a1.klein.mp4`.
            for file in files where OfflineFassung.gehoert(dateiname: file.lastPathComponent, zu: assetId) {
                try? fm.removeItem(at: file)
            }
        }
    }

    private func cleanEmptyDirectories() {
        let fm = FileManager.default
        guard let months = try? fm.contentsOfDirectory(at: Self.cacheDirectory, includingPropertiesForKeys: nil) else { return }
        for monthDir in months {
            let contents = (try? fm.contentsOfDirectory(at: monthDir, includingPropertiesForKeys: nil)) ?? []
            if contents.isEmpty {
                try? fm.removeItem(at: monthDir)
            }
        }
    }

    private func parseDurationSeconds(_ duration: String) -> Double? {
        // Format: "HH:MM:SS.mmm" or "MM:SS.mmm" or "SS.mmm"
        let components = duration.split(separator: ":").map(String.init)
        switch components.count {
        case 3:
            let h = Double(components[0]) ?? 0
            let m = Double(components[1]) ?? 0
            let s = Double(components[2]) ?? 0
            return h * 3600 + m * 60 + s
        case 2:
            let m = Double(components[0]) ?? 0
            let s = Double(components[1]) ?? 0
            return m * 60 + s
        case 1:
            return Double(components[0])
        default:
            return nil
        }
    }
}
