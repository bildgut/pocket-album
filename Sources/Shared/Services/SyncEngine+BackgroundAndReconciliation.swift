import Foundation
import SwiftData

// MARK: - Background Sync Helpers (completely off @MainActor)

/// Mirror the server's album list into SwiftData. Returns true if anything
/// changed (album added/removed/renamed, cover or asset count changed, …).
///
/// `internal` statt `private`, damit die Tests sie direkt aufrufen können —
/// wie `applySyncStreamResults` weiter unten. Der Abgleich löscht lokale
/// Albumzeilen; das gehört abgedeckt.
func applyAlbumSync(
    owned: [Album],
    shared: [Album],
    container: ModelContainer
) throws -> Bool {
    let bgContext = ModelContext(container)
    bgContext.autosaveEnabled = false
    var changed = false

    let existingAlbums = try bgContext.fetch(FetchDescriptor<CachedAlbum>())
    var existingById: [String: CachedAlbum] = [:]
    for album in existingAlbums {
        existingById[album.albumId] = album
    }

    // Remove albums that no longer exist on the server
    let serverAlbumIds = Set(owned.map(\.id)).union(shared.map(\.id))
    for existing in existingAlbums where !serverAlbumIds.contains(existing.albumId) {
        bgContext.delete(existing)
        changed = true
    }

    func upsert(_ album: Album, isShared: Bool) {
        if let existing = existingById[album.id] {
            if existing.update(from: album) { changed = true }
            if existing.isShared != isShared {
                existing.isShared = isShared
                changed = true
            }
        } else {
            let cached = CachedAlbum(from: album)
            cached.isShared = isShared
            bgContext.insert(cached)
            changed = true
        }
    }
    // An owned album that is also shared appears in BOTH lists — upsert each
    // album exactly once (shared wins) or the isShared flag flaps every cycle
    // and reports a phantom change.
    let sharedIds = Set(shared.map(\.id))
    for album in owned where !sharedIds.contains(album.id) {
        upsert(album, isShared: false)
    }
    for album in shared {
        upsert(album, isShared: true)
    }

    try bgContext.save()
    return changed
}

/// Apply sync stream results to SwiftData on the CALLING thread.
/// This is a free function — NOT on @MainActor — so it runs on whatever
/// thread the caller is on (should be a background thread from Task.detached).
///
/// `internal` statt `private`, damit die Tests sie direkt aufrufen können.
func applySyncStreamResults(
    upserted: [SyncAsset],
    deleted: [String],
    container: ModelContainer,
    gridIndex: GridIndexStore = .shared,
    albumMembership: AlbumMembershipStore = .shared
) throws -> (Int, [String]) {
    let bgContext = ModelContext(container)
    bgContext.autosaveEnabled = false

    // Apply upserts in batches (batched SwiftData lookup statt N+1)
    var upsertCount = 0
    var changedIds = Set<String>()
    let existingList = OfflineDownloadManager.fetchCachedAssets(
        ids: upserted.map(\.id) + deleted,
        excludeTrashed: false,
        in: bgContext
    )
    var existingById = Dictionary(uniqueKeysWithValues: existingList.map { ($0.assetId, $0) })

    for syncAsset in upserted {
        let assetId = syncAsset.id

        // Gesperrte Assets werden nie lokal gespeichert – sie sind nur live
        // abrufbar (der gesperrte Ordner lädt direkt über die API). Wandert ein
        // bereits gecachtes Asset dorthin, muss der vorhandene Datensatz weg:
        // "locked" bildet sich auf keines der Flags ab, das Asset bliebe sonst
        // mit Dateiname, Datum und Thumbhash im Store liegen. Gleiche Regel wie
        // in GridIndexStore.upsertFromSync.
        if syncAsset.visibility == "locked" {
            if let existing = existingById.removeValue(forKey: assetId) {
                bgContext.delete(existing)
                changedIds.insert(assetId)
            }
            continue
        }

        if let existing = existingById[assetId] {
            if existing.update(fromSync: syncAsset) {
                changedIds.insert(syncAsset.id)
            }
        } else {
            let inserted = CachedAsset(fromSync: syncAsset)
            bgContext.insert(inserted)
            existingById[assetId] = inserted
            changedIds.insert(syncAsset.id)
        }
        upsertCount += 1

        // Save in batches of 500 to reduce memory pressure
        if upsertCount % 500 == 0 {
            try bgContext.save()
        }
    }

    // Apply deletions. AssetDeleteV1 means the asset row is GONE on the server
    // (permanent delete / emptied trash) — plain trashing arrives as an AssetV1
    // upsert with deletedAt set. So remove the asset locally instead of merely
    // flagging it trashed, otherwise it lingers in the local trash view.
    for deletedId in deleted {
        if let cached = existingById.removeValue(forKey: deletedId) {
            bgContext.delete(cached)
        }
        changedIds.insert(deletedId)
    }

    try bgContext.save()

    // Keep grid index in sync
    gridIndex.upsertFromSync(upserted)
    if !deleted.isEmpty {
        gridIndex.delete(ids: deleted)
        albumMembership.removeAssets(ids: deleted)
    }

    return (upsertCount, Array(changedIds))
}

/// Ergebnis eines EXIF-Batch-Abgleichs gegen den lokalen Bestand.
struct SyncExifApplyResult {
    /// Asset lokal vorhanden — EXIF wurde angewendet (auch wenn wertgleich).
    let matched: [SyncAssetExif]
    /// Teilmenge von `matched`: mindestens ein Feld hat sich geändert.
    let changedIds: [String]
    /// Kein lokales Asset. Entweder ein Nachzügler (Asset kommt in einem
    /// späteren Batch) oder absichtlich nicht gespeichert (gesperrt) —
    /// die Unterscheidung trifft der Aufrufer per Einmal-Retry am Laufende.
    let unmatched: [SyncAssetExif]
}

/// Ergebnis von ``applySyncEditResults(upserts:deletedEditIds:container:)``.
struct SyncEditApplyResult: Equatable {
    /// Assets mit (mindestens) einer Bearbeitung aus diesem Batch.
    let marked: [String]
    /// Assets, deren letzte Server-Bearbeitung in diesem Batch entfernt wurde.
    let unmarked: [String]
}

/// Wendet Bearbeitungen aus dem Sync-Stream (`AssetEditsV1`) auf `CachedAssetEdit` an.
///
/// Je Server-Bearbeitung eine Zeile mit der echten Edit-ID; beim Start liest
/// `LibraryViewModel` daraus die Markierungen. Erst die Löschungen, dann die neuen:
/// Der Server ersetzt beim erneuten Drehen alle Bearbeitungen (`PUT /edits`), schickt
/// also Löschen und Anlegen desselben Assets — in dieser Reihenfolge bleibt es markiert.
///
/// Verliert ein Asset seine letzte Server-Bearbeitung, fällt auch der Vermerk des
/// eigenen Drehens (`local-<assetId>`) — er überbrückt nur die Zeit, bis der Stream die
/// Bearbeitung meldet. Sonst hinge `edited=true` an einem Foto, dessen Bearbeitung im
/// Web zurückgenommen wurde.
///
/// Bewusst ohne `EditedAssetsStore`: Der Aufrufer setzt die Markierungen. So bleibt die
/// Funktion mit einem In-Memory-Container testbar.
func applySyncEditResults(
    upserts: [SyncAssetEditV1],
    deletedEditIds: [String],
    container: ModelContainer
) throws -> SyncEditApplyResult {
    guard !upserts.isEmpty || !deletedEditIds.isEmpty else {
        return SyncEditApplyResult(marked: [], unmarked: [])
    }
    let context = ModelContext(container)
    context.autosaveEnabled = false

    var touchedByDelete = Set<String>()
    if !deletedEditIds.isEmpty {
        let ids = Set(deletedEditIds)
        let descriptor = FetchDescriptor<CachedAssetEdit>(predicate: #Predicate { ids.contains($0.id) })
        for row in try context.fetch(descriptor) {
            touchedByDelete.insert(row.assetId)
            context.delete(row)
        }
    }

    var marked: [String] = []
    var seenMarked = Set<String>()
    if !upserts.isEmpty {
        let ids = Set(upserts.map(\.id))
        let descriptor = FetchDescriptor<CachedAssetEdit>(predicate: #Predicate { ids.contains($0.id) })
        let existing = Set(try context.fetch(descriptor).map(\.id))
        for edit in upserts {
            if !existing.contains(edit.id) {
                context.insert(CachedAssetEdit(
                    id: edit.id, assetId: edit.assetId,
                    brightness: nil, contrast: nil, saturation: nil, rotation: nil
                ))
            }
            if seenMarked.insert(edit.assetId).inserted { marked.append(edit.assetId) }
        }
    }
    try context.save()

    var unmarked: [String] = []
    for assetId in touchedByDelete.subtracting(seenMarked).sorted() {
        let descriptor = FetchDescriptor<CachedAssetEdit>(predicate: #Predicate { $0.assetId == assetId })
        let remaining = try context.fetch(descriptor)
        let localId = "local-\(assetId)"
        guard !remaining.contains(where: { $0.id != localId }) else { continue }
        for row in remaining { context.delete(row) }
        unmarked.append(assetId)
    }
    try context.save()

    return SyncEditApplyResult(marked: marked, unmarked: unmarked)
}

/// Wendet EXIF-Zeilen aus dem Sync-Stream auf den SwiftData-Bestand an.
///
/// Bewusst ohne Grid-Index-Zugriff: Der Aufrufer reicht `matched` an
/// `GridIndexStore.updateExifFromSync` weiter. So bleibt diese Funktion mit
/// einem In-Memory-Container testbar, ohne in den echten Index zu schreiben.
func applySyncExifResults(
    _ exifs: [SyncAssetExif],
    container: ModelContainer
) throws -> SyncExifApplyResult {
    guard !exifs.isEmpty else {
        return SyncExifApplyResult(matched: [], changedIds: [], unmatched: [])
    }

    let bgContext = ModelContext(container)
    bgContext.autosaveEnabled = false

    var matched: [SyncAssetExif] = []
    var changedIds: [String] = []
    var unmatched: [SyncAssetExif] = []

    // In 500er-Häppchen: ein FetchDescriptor pro Häppchen statt pro Asset,
    // und die Prädikat-IN-Liste bleibt handlich (gleiches Maß wie die
    // Batch-Saves in applySyncStreamResults).
    var offset = 0
    while offset < exifs.count {
        let chunk = Array(exifs[offset..<min(offset + 500, exifs.count)])
        offset += chunk.count

        let ids = Set(chunk.map(\.assetId))
        let descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate { ids.contains($0.assetId) }
        )
        let cachedById = Dictionary(
            uniqueKeysWithValues: try bgContext.fetch(descriptor).map { ($0.assetId, $0) }
        )

        for exif in chunk {
            guard let cached = cachedById[exif.assetId] else {
                unmatched.append(exif)
                continue
            }
            if cached.update(fromSyncExif: exif) {
                changedIds.append(exif.assetId)
            }
            matched.append(exif)
        }
        try bgContext.save()
    }

    return SyncExifApplyResult(matched: matched, changedIds: changedIds, unmatched: unmatched)
}

// MARK: - Deletion Reconciliation

/// Pure decision logic for deletion reconciliation, kept free of SwiftData and
/// networking so it can be unit-tested.
///
/// The server-ID sweep uses offset pagination over a dataset that can mutate
/// mid-sweep (new uploads, live-photo motion parts flipping to hidden), so an
/// asset missing from the sweep is only a *candidate* for deletion — it must be
/// verified individually before being marked trashed. The reverse direction is
/// the self-healing path: a locally trashed asset that shows up in the sweep is
/// alive on the server and gets its flag cleared.
enum DeletionReconciler {
    struct Partition: Equatable {
        /// Local, not trashed, absent from the server sweep — verify against
        /// the server before marking trashed.
        var missingCandidates: [String] = []
        /// Local, marked trashed, but present in the server sweep — restore.
        var restoreIds: [String] = []
    }

    static func partition(
        localNonTrashedIds: [String],
        localTrashedIds: [String],
        serverIds: Set<String>
    ) -> Partition {
        Partition(
            missingCandidates: localNonTrashedIds.filter { !serverIds.contains($0) },
            restoreIds: localTrashedIds.filter { serverIds.contains($0) }
        )
    }

    /// Was mit einem lokal als gelöscht markierten Asset geschieht, das im
    /// Server-Papierkorb **fehlt**.
    enum PurgeVerdict: Equatable {
        /// Serverseitig endgültig gelöscht — der lokale Datensatz darf weg.
        case purge
        /// Lebt auf dem Server: anderswo aus dem Papierkorb geholt. Die lokale
        /// Markierung ist falsch und wird aufgehoben.
        case restore
        /// Widerspruch (Server meldet „im Papierkorb", die Papierkorbliste kannte
        /// es aber nicht) — nichts tun und beim nächsten Lauf erneut ansehen.
        case keep
    }

    /// Aus „fehlt im Server-Papierkorb" folgt **nicht** „endgültig gelöscht": Genau
    /// so sieht auch ein Asset aus, das auf einem anderen Gerät wiederhergestellt
    /// wurde. Die beiden auseinanderzuhalten kostet einen Einzelabruf — ihn zu
    /// sparen kostet im Zweifel das Asset, denn der Papierkorb-Abgleich löscht den
    /// lokalen Datensatz, und der Delta-Sync holt ihn nicht zurück: Seine
    /// Wiederherstellung liegt dann bereits vor dem Checkpoint.
    ///
    /// Dieselbe Unterscheidung trifft `partition` weiter oben schon in der
    /// Gegenrichtung (`restoreIds`).
    static func purgeVerdict(serverState: ImmichAPIClient.AssetServerState) -> PurgeVerdict {
        switch serverState {
        case .deleted: .purge
        case .alive: .restore
        case .trashed: .keep
        }
    }

    /// Der Wert, der nach einem Löschabgleich in `lastDeletionReconcileAt` gehört.
    ///
    /// Ein Lauf prüft höchstens `verifyCap` Kandidaten und lässt die aus, deren
    /// Einzelabruf an einem vorübergehenden Fehler scheiterte. Beides heißt: Es ist
    /// noch Arbeit offen. Ein Stempel auf `now` behauptete dagegen einen fertigen
    /// Lauf, und der nächste käme erst nach `interval` (sechs Stunden). Bei 3 000
    /// Kandidaten wären das 36 Stunden, in denen serverseitig gelöschte Aufnahmen
    /// weiter in der Timeline stehen.
    ///
    /// Der Papierkorb-Abgleich löst dasselbe Problem, indem er den Zeitstempel bei
    /// vollem Deckel gar nicht setzt (`if !purgeBacklog`). Wörtlich übernehmen lässt
    /// sich das hier nicht: Dieser Abgleich lädt zuvor **alle** Server-IDs, was bei
    /// großen Bibliotheken Minuten dauert und laut dem Kommentar an seinem Aufrufer
    /// die übrige Sync-Pipeline verdrängt. Liefe er nach jedem gedeckelten Lauf
    /// sofort wieder, träte an die Stelle der langen Wartezeit ein Dauerlauf.
    ///
    /// Deshalb eine kurze Nachfrist: zurückdatiert um `interval - backlogRetryDelay`,
    /// womit der nächste Sync nach `backlogRetryDelay` wieder abgleichen darf.
    static func reconcileStamp(
        now: Date,
        candidateCount: Int,
        verifyCap: Int,
        unverifiedCount: Int,
        interval: TimeInterval,
        backlogRetryDelay: TimeInterval
    ) -> Date {
        let vollstaendig = candidateCount <= verifyCap && unverifiedCount == 0
        return vollstaendig ? now : now.addingTimeInterval(backlogRetryDelay - interval)
    }

    /// Nachfrist bis zum nächsten Löschabgleich, wenn der letzte Lauf Arbeit
    /// offen lassen musste. Lang genug, dass die regulären Sync-Zyklen (30–60 s)
    /// dazwischen durchkommen.
    static let reconcileBacklogRetryDelay: TimeInterval = 10 * 60
}
