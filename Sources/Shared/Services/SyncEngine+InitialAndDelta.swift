import Foundation
import SwiftData

extension SyncEngine {
    // MARK: - Initial Sync

    /// Uhrenversatz zwischen Mac und Server, abgezogen vom Checkpoint.
    private static let checkpointSkewBuffer: TimeInterval = 10

    /// Der Checkpoint des nächsten Laufs — bezogen auf den **Beginn** dieses Laufs.
    ///
    /// Nicht auf sein Ende: `updatedAfter` fragt nach Serverzeit, und alles, was
    /// *während* des Laufs auf dem Server passiert, hat ein `updatedAt` zwischen
    /// Beginn und Ende. Ein Checkpoint aus `Date()` schöbe sich darüber hinweg, und
    /// der nächste Lauf fragte erst ab diesem späteren Punkt — die Änderungen wären
    /// still verloren. Genau die Gefahr benennt der Kommentar am Aufrufer seit jeher;
    /// er bezifferte das Fenster nur mit den 10 Sekunden Uhrenversatz statt mit der
    /// Laufzeit, die daneben als `lastSyncDuration` steht und Minuten betragen kann.
    ///
    /// Der Preis ist eine Überlappung: Der nächste Lauf sieht noch einmal, was dieser
    /// schon geholt hat. Upserts sind idempotent, das kostet eine Abfrage.
    static func nextCheckpoint(runStartedAt: Date) -> Date {
        runStartedAt.addingTimeInterval(-checkpointSkewBuffer)
    }

    func performInitialSync(syncState: SyncState) async -> SyncRunResult {
        isSyncing = true
        syncError = nil
        syncStatus = "Starting initial sync…"
        let startTime = Date()

        do {
            // Get total count for progress reporting
            let stats = try await apiClient.getAssetStatistics()
            let expectedTotal = stats.total
            var totalSynced = 0
            var cursor: String? = nil
            var pageNumber = 1
            var seenCursors = Set<String>()

            while true {
                try Task.checkCancellation()
                let pageStart = Date()
                syncStatus = "Syncing \(totalSynced.formatted()) / \(expectedTotal.formatted()) assets…"
                syncProgress = expectedTotal > 0 ? Double(totalSynced) / Double(expectedTotal) : 0

                let assetPage = try await apiClient.searchAssets(cursor: cursor, size: 1000)

                let items = assetPage.items ?? []
                if items.isEmpty { break }

                // Batch insert into SwiftData & keep grid index in sync off-@MainActor.
                let container = modelContext.container
                let gridIndex = self.gridIndex
                try await Task.detached(priority: .userInitiated) {
                    let bgContext = ModelContext(container)
                    bgContext.autosaveEnabled = false
                    for asset in items {
                        let cached = CachedAsset(from: asset)
                        bgContext.insert(cached)
                    }
                    try bgContext.save()
                    gridIndex.upsertFromExifFetch(items)
                }.value

                // Rollback clears tracked objects after save — prevents progressive slowdown
                modelContext.rollback()

                totalSynced += items.count
                let archivedCount = items.filter { $0.isArchived }.count
                let pageTime = String(format: "%.1f", Date().timeIntervalSince(pageStart))
                AppLogger.sync.info("Page \(pageNumber): \(items.count) assets (\(archivedCount) archived) in \(pageTime)s (total: \(totalSynced))")

                let nextCursor = assetPage.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
                guard let nextCursor else {
                    break
                }
                guard seenCursors.insert(nextCursor).inserted else {
                    throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
                }
                cursor = nextCursor
                pageNumber += 1
            }

            // Sync albums (owned)
            syncStatus = "Syncing albums…"
            let albums = try await apiClient.getAlbums()
            let container = modelContext.container
            let albumTask = Task.detached(priority: .userInitiated) {
                let bgContext = ModelContext(container)
                bgContext.autosaveEnabled = false
                for album in albums {
                    let cached = CachedAlbum(from: album)
                    bgContext.insert(cached)
                }
                try bgContext.save()
            }
            try await albumTask.value

            // Sync shared albums
            syncStatus = "Syncing shared albums…"
            let sharedAlbums = try await apiClient.getSharedAlbums()
            let sharedTask = Task.detached(priority: .userInitiated) {
                let bgContext = ModelContext(container)
                bgContext.autosaveEnabled = false
                for album in sharedAlbums {
                    let cached = CachedAlbum(from: album)
                    cached.isShared = true
                    bgContext.insert(cached)
                }
                try bgContext.save()
            }
            try await sharedTask.value

            syncState.isInitialSyncComplete = true
            let checkpoint = Self.nextCheckpoint(runStartedAt: startTime)
            syncState.lastSyncTimestamp = checkpoint
            self.lastSyncDate = checkpoint
            syncState.totalAssetCount = totalSynced
            syncState.lastSyncDuration = Date().timeIntervalSince(startTime)
            syncState.syncTransport = .initial
            try modelContext.save()
            // Persistenter Flag — ConnectionManager liest ihn beim Kaltstart ohne Netz,
            // um zu entscheiden ob der Offline-Modus verfügbar ist.
            AppEnvironment.defaults.set(true, forKey: "hasCompletedInitialSync")

            syncStatus = "Sync complete — \(totalSynced.formatted()) assets"
            syncProgress = 1.0
            currentTransport = .initial
            AppLogger.sync.info("Initial sync complete: \(totalSynced) assets in \(String(format: "%.1f", syncState.lastSyncDuration))s")
            return SyncRunResult(changedCount: totalSynced, transport: .initial)

        } catch {
            syncError = "Sync failed: \(error.localizedDescription)"
            syncStatus = "Sync error"
            AppLogger.sync.error("Initial sync error: \(error)")
            return SyncRunResult(changedCount: 0, transport: .none)
        }
    }

    // MARK: - Delta Sync

    func performDeltaSync(syncState: SyncState, trigger: SyncTrigger) async -> SyncRunResult {
        guard let lastSync = syncState.lastSyncTimestamp else {
            // If no timestamp, fall back to initial sync
            return await performInitialSync(syncState: syncState)
        }

        // Keep capability flags updated in persisted state.
        syncState.streamAuthAvailable = (syncStreamClient != nil)

        // The polling path carries the self-healing reconciliation (sweep-miss
        // verification, wrongly-trashed restore, trash purge) that the stream
        // path lacks. Run it as a "deep sync" for every manual sync and at least
        // once per interval, even while stream sync is healthy — otherwise
        // "Empty trash" on web or a wrongly-trashed asset never heals locally.
        let deepSyncInterval: TimeInterval = 6 * 60 * 60
        let timeSinceReconcile = syncState.lastDeletionReconcileAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let needsDeepSync = trigger == .manual || timeSinceReconcile > deepSyncInterval

        // Try Sync Stream API first (if available and not previously marked unsupported).
        if !needsDeepSync, syncState.serverSupportsStream, let streamClient = syncStreamClient {
            do {
                let result = try await performStreamDeltaSync(syncState: syncState, client: streamClient, trigger: trigger)

                // Einmaliger Checksum-Backfill nach der Grid-v9-Migration:
                // Checkpoint für AssetV2 löschen und sofort erneut streamen —
                // der Replay (~155k Zeilen, gemessen <1 min) füllt die neue
                // Spalte. Die EXIF-Checkpoints bleiben stehen. Die Marke
                // fällt erst nach einem erfolgreichen Replay; jeder
                // Fehlschlag lässt sie stehen, der nächste Sync wiederholt.
                //
                // AssetDeleteV1 wird bewusst NICHT mit zurückgesetzt: Der
                // Delete-Zweig von `applySyncStreamResults` trägt seine IDs
                // ungeprüft (ohne Diff) in `changedIds` ein — ein Tombstone-
                // Replay würde changedIds fluten und einen Cache-/
                // Notification-Sturm auslösen. Checksums stecken ausschließlich
                // in AssetV2-Zeilen, der Delete-Checkpoint bringt für den
                // Backfill nichts.
                let gridIndex = self.gridIndex
                let checksumBackfill = await Task.detached(priority: .utility) { () -> Bool? in
                    guard gridIndex.isChecksumBackfillPending() else { return nil }
                    return gridIndex.checksumColumnComplete()
                }.value
                if let checksumComplete = checksumBackfill {
                    switch checksumComplete {
                    case true:
                        await Task.detached(priority: .utility) {
                            gridIndex.clearChecksumBackfillPending()
                        }.value
                        AppLogger.sync.info("Checksum-Backfill: Spalte bereits vollständig — kein Replay nötig")
                    case false:
                        var deleteAcksSucceeded = false
                        do {
                            try await streamClient.deleteAcks(types: ["AssetV2"])
                            deleteAcksSucceeded = true
                            AppLogger.sync.info("Checksum-Backfill: Checkpoint zurückgesetzt, Replay startet")
                        } catch SyncStreamError.ackFailed(404), SyncStreamError.ackFailed(405) {
                            await Task.detached(priority: .utility) {
                                gridIndex.clearChecksumBackfillPending()
                            }.value
                            AppLogger.sync.info("Server kennt DELETE /sync/ack nicht — Backfill entfällt, Spalte füllt sich über den Polling-Pfad")
                        } catch {
                            let fallbackReason = markFallbackReason(error: error, syncState: syncState)
                            let attempts = await Task.detached(priority: .utility) {
                                let count = gridIndex.registerChecksumBackfillFailure()
                                if count >= GridIndexStore.checksumBackfillMaxAttempts {
                                    gridIndex.clearChecksumBackfillPending()
                                }
                                return count
                            }.value
                            if attempts >= GridIndexStore.checksumBackfillMaxAttempts {
                                AppLogger.sync.warning("Checksum-Backfill: \(attempts). Fehlschlag beim Checkpoint-Reset (\(fallbackReason)) — Versuchsbudget aufgebraucht, Marke fällt: \(error)")
                            } else {
                                AppLogger.sync.error("Checksum-Backfill: Checkpoint-Reset fehlgeschlagen (\(fallbackReason), Versuch \(attempts)/\(GridIndexStore.checksumBackfillMaxAttempts)) — nächster Sync versucht erneut: \(error)")
                            }
                        }

                        if deleteAcksSucceeded {
                            do {
                                _ = try await performStreamDeltaSync(syncState: syncState, client: streamClient)
                                await Task.detached(priority: .utility) {
                                    gridIndex.clearChecksumBackfillPending()
                                }.value
                                AppLogger.sync.info("Checksum-Backfill abgeschlossen")
                            } catch {
                                let fallbackReason = markFallbackReason(error: error, syncState: syncState)
                                let attempts = await Task.detached(priority: .utility) {
                                    let count = gridIndex.registerChecksumBackfillFailure()
                                    if count >= GridIndexStore.checksumBackfillMaxAttempts {
                                        gridIndex.clearChecksumBackfillPending()
                                    }
                                    return count
                                }.value
                                if attempts >= GridIndexStore.checksumBackfillMaxAttempts {
                                    AppLogger.sync.warning("Checksum-Backfill: \(attempts). Fehlschlag beim Replay (\(fallbackReason)) — Versuchsbudget aufgebraucht, Marke fällt: \(error)")
                                } else {
                                    AppLogger.sync.error("Checksum-Backfill: Replay fehlgeschlagen (\(fallbackReason), Versuch \(attempts)/\(GridIndexStore.checksumBackfillMaxAttempts)) — nächster Sync versucht erneut: \(error)")
                                }
                            }
                        }
                    }
                }

                let orientationPending = await Task.detached(priority: .utility) {
                    gridIndex.isOrientationBackfillPending()
                }.value
                if orientationPending {
                    await runOrientationBackfill(syncState: syncState, client: streamClient)
                }

                return result
            } catch {
                let fallbackReason = markFallbackReason(error: error, syncState: syncState)
                AppLogger.sync.warning("Stream sync failed (\(fallbackReason)), falling back to polling: \(error)")
                // Fall through to polling
            }
        }

        syncError = nil
        syncStatus = "Checking for changes…"
        let startTime = Date()

        do {
            // One-time fix: if >90% of assets are marked as trashed, the cache
            // was corrupted by the broken getTrash() sync. Purge and re-sync.
            if !hasCheckedTrashCorruption {
                let container = modelContext.container
                let (trashedCount, totalLocal) = try await Task.detached(priority: .utility) {
                    let bg = ModelContext(container)
                    let trashedPredicate = #Predicate<CachedAsset> { $0.isTrashed == true }
                    let trashed = try bg.fetchCount(FetchDescriptor(predicate: trashedPredicate))
                    let total = try bg.fetchCount(FetchDescriptor<CachedAsset>())
                    return (trashed, total)
                }.value
                hasCheckedTrashCorruption = true

                if trashedCount > 0 && totalLocal > 0 && Double(trashedCount) / Double(totalLocal) > 0.9 {
                    AppLogger.sync.warning("Detected corrupted trash flags (\(trashedCount)/\(totalLocal)) — purging cache for fresh sync")
                    try modelContext.delete(model: CachedAsset.self)
                    try modelContext.save()
                    syncState.isInitialSyncComplete = false
                    try modelContext.save()
                    return await performInitialSync(syncState: syncState)
                }
            }

            // Quick check: did the total count change?
            let stats = try await apiClient.getAssetStatistics()
            let serverTotal = stats.total

            // Fetch assets modified since last sync.
            // `processedCount` zählt alles, was im Delta-Fenster ankam,
            // `updatedIds` nur das, was sich lokal wirklich geändert hat. Beides
            // auseinanderzuhalten ist wichtig, weil der Checkpoint mit 10 s
            // Sicherheitspuffer gesetzt wird: dieselben Assets laufen dadurch
            // regelmäßig mehrfach durch, ohne sich zu ändern.
            var processedCount = 0
            var updatedIds = Set<String>()
            var cursor: String? = nil
            var seenCursors = Set<String>()

            while true {
                try Task.checkCancellation()
                let assetPage = try await apiClient.searchAssets(updatedAfter: lastSync, cursor: cursor, size: 1000)

                let items = assetPage.items ?? []
                if items.isEmpty { break }

                let container = modelContext.container
                let gridIndex = self.gridIndex
                let (pageProcessedCount, pageUpdatedIds) = try await Task.detached(priority: .userInitiated) {
                    let bgContext = ModelContext(container)
                    bgContext.autosaveEnabled = false

                    var count = 0
                    var ids = Set<String>()

                    let existingMatches = OfflineDownloadManager.fetchCachedAssets(
                        ids: items.map(\.id),
                        excludeTrashed: false,
                        in: bgContext
                    )
                    var existingById = Dictionary(uniqueKeysWithValues: existingMatches.map { ($0.assetId, $0) })

                    for asset in items {
                        if let existing = existingById[asset.id] {
                            if existing.update(from: asset) {
                                ids.insert(asset.id)
                            }
                        } else {
                            let cached = CachedAsset(from: asset)
                            bgContext.insert(cached)
                            existingById[asset.id] = cached
                            ids.insert(asset.id)
                        }
                        count += 1
                    }
                    try bgContext.save()
                    gridIndex.upsertFromExifFetch(items)
                    return (count, ids)
                }.value

                processedCount += pageProcessedCount
                updatedIds.formUnion(pageUpdatedIds)

                let nextCursor = assetPage.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
                guard let nextCursor else {
                    break
                }
                guard seenCursors.insert(nextCursor).inserted else {
                    throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
                }
                cursor = nextCursor
            }

            // Handle deletions.
            // The full-ID sweep downloads EVERY server asset id (one page per 1000
            // assets) — for large libraries that takes minutes, starves the sync
            // pipeline (push-triggered syncs queue behind it), and the long request
            // chain dies on any network blip. So it runs only as part of a "deep
            // sync": manual trigger or every 6 hours. Regular trash/restore arrives
            // via updatedAfter deltas anyway (trashing bumps updatedAt).
            //
            // NOTE: server/local count equality is NOT a usable trigger — the stats
            // endpoint and the local cache count different populations (hidden
            // live-photo motion parts, archived), so they disagree permanently and
            // would force the sweep on every cycle.
            let reconcileInterval: TimeInterval = 6 * 60 * 60
            let timeSinceLastReconcile = syncState.lastDeletionReconcileAt.map { Date().timeIntervalSince($0) } ?? .infinity
            let shouldReconcileDeletions = trigger == .manual
                || timeSinceLastReconcile > reconcileInterval

            var deletedIds = [String]()
            var restoredIds = [String]()
            if shouldReconcileDeletions {
                isSilentBackground = true
                syncStatus = "Pruefe geloeschte Medien…"
                // Die lokale Zahl erst hier ermitteln. Sie stand vorher außerhalb
                // dieses `if` und lief damit bei **jedem** Zyklus (30–60 s) — ein
                // `fetchCount` mit Prädikat über 155 000 `CachedAsset` auf dem
                // Main-Actor, dessen einziger Abnehmer diese Log-Zeile ist. Die
                // fällt alle sechs Stunden an.
                //
                // `serverTotal` bleibt oben: Das hat einen zweiten Abnehmer
                // (`syncState.totalAssetCount`).
                let notTrashedPredicate = #Predicate<CachedAsset> { $0.isTrashed == false }
                let actualLocalCount = try modelContext.fetchCount(
                    FetchDescriptor(predicate: notTrashedPredicate)
                )
                AppLogger.sync.debug("Reconciling: server \(serverTotal), local \(actualLocalCount) (trigger=\(trigger.rawValue))")

                // Fetch all server asset IDs via lightweight ID-only projection (ohne EXIF).
                var reconcileFilter = SearchFilter()
                reconcileFilter.trashedAt = .isNull
                let serverIds = Set(try await apiClient.searchAllAssetIds(filter: reconcileFilter))

                // Partition local state against the sweep (off-main). The
                // trashed set is the UNION of both stores — grid index and
                // SwiftData have historically diverged, and a wrong flag in
                // either one hides the asset from the timeline.
                let container = modelContext.container
                let gridIndex = self.gridIndex
                let sweepIds = serverIds
                let partition = try await Task.detached(priority: .userInitiated) {
                    let bgContext = ModelContext(container)
                    var nonTrashed = [String]()
                    var trashed = Set(gridIndex.allTrashedIds())
                    var descriptor = FetchDescriptor<CachedAsset>()
                    descriptor.propertiesToFetch = [\.assetId, \.isTrashed]
                    for local in try bgContext.fetch(descriptor) {
                        if local.isTrashed {
                            trashed.insert(local.assetId)
                        } else if !trashed.contains(local.assetId) {
                            nonTrashed.append(local.assetId)
                        }
                    }
                    return DeletionReconciler.partition(
                        localNonTrashedIds: nonTrashed,
                        localTrashedIds: Array(trashed),
                        serverIds: sweepIds
                    )
                }.value

                // The sweep uses offset pagination over a dataset that can mutate
                // mid-sweep (new uploads, live-photo motion parts flipping to
                // hidden), so a miss is not proof of deletion — confirm each
                // candidate individually before trashing it. Capped per run;
                // leftovers are retried on the next reconcile.
                var confirmedTrashIds = [String]()
                var unverifiedCount = 0
                let verifyCap = 500
                if partition.missingCandidates.count > verifyCap {
                    AppLogger.sync.warning("Reconcile: \(partition.missingCandidates.count) sweep misses — verifying first \(verifyCap) this run")
                }
                for candidateId in partition.missingCandidates.prefix(verifyCap) {
                    if Task.isCancelled { break }
                    do {
                        switch try await apiClient.fetchAssetServerState(id: candidateId) {
                        case .deleted, .trashed:
                            confirmedTrashIds.append(candidateId)
                        case .alive:
                            break // sweep miss (pagination race) — leave untouched
                        }
                    } catch is CancellationError {
                        break
                    } catch let urlError as URLError where urlError.code == .cancelled {
                        break
                    } catch {
                        unverifiedCount += 1 // transient error — leave untouched this run
                    }
                }

                if !confirmedTrashIds.isEmpty || !partition.restoreIds.isEmpty {
                    let trashSet = Set(confirmedTrashIds)
                    let restoreSet = Set(partition.restoreIds)
                    let targetIds = Array(trashSet.union(restoreSet))
                    let trashIdsSnapshot = confirmedTrashIds
                    let restoreIdsSnapshot = partition.restoreIds
                    try await Task.detached(priority: .userInitiated) {
                        let bgContext = ModelContext(container)
                        bgContext.autosaveEnabled = false
                        for local in OfflineDownloadManager.fetchCachedAssets(
                            ids: targetIds,
                            excludeTrashed: false,
                            in: bgContext
                        ) {
                            if trashSet.contains(local.assetId) {
                                local.isTrashed = true
                            } else if restoreSet.contains(local.assetId), local.isTrashed {
                                local.isTrashed = false
                            }
                        }
                        try bgContext.save()
                        gridIndex.markTrashed(ids: trashIdsSnapshot)
                        gridIndex.unmarkTrashed(ids: restoreIdsSnapshot)
                    }.value

                    deletedIds.append(contentsOf: confirmedTrashIds)
                    restoredIds.append(contentsOf: partition.restoreIds)
                    modelContext.rollback()
                    AppLogger.sync.info("Reconcile: trashed \(confirmedTrashIds.count), restored \(partition.restoreIds.count) wrongly-trashed, \(unverifiedCount) unverified (of \(partition.missingCandidates.count) sweep misses)")
                }
                // Ein gedeckelter oder unvollständig geprüfter Lauf darf sich nicht als
                // erledigt eintragen — sonst wartet der Rest die vollen sechs Stunden.
                // Begründung und Rechnung stehen an `reconcileStamp`.
                syncState.lastDeletionReconcileAt = DeletionReconciler.reconcileStamp(
                    now: Date(),
                    candidateCount: partition.missingCandidates.count,
                    verifyCap: verifyCap,
                    unverifiedCount: unverifiedCount,
                    interval: reconcileInterval,
                    backlogRetryDelay: DeletionReconciler.reconcileBacklogRetryDelay
                )
                if partition.missingCandidates.count > verifyCap || unverifiedCount > 0 {
                    AppLogger.sync.info("Reconcile: Rückstand offen (\(partition.missingCandidates.count) Kandidaten, \(unverifiedCount) ungeprüft) — nächster Abgleich in \(Int(DeletionReconciler.reconcileBacklogRetryDelay / 60)) min statt in \(Int(reconcileInterval / 3600)) h")
                }
                isSilentBackground = false
            }

            // Sync albums (owned + shared) into SwiftData; notifies UI on changes
            try await syncAlbumsToCache()

            // Sync stacks into GridIndexStore
            await syncStacksToCache()

            // Reconcile trash: remove locally-trashed assets that no longer exist in server trash.
            // This handles the case where the user empties the trash on the Immich web/app —
            // those permanently-deleted assets must also vanish from our local trash view.
            //
            // PERFORMANCE: This is expensive (paginates server trash), so we only run it
            // if it hasn't run in the last 24 hours, or if this is a manual sync.
            var purgedTrashIds: [String] = []
            let oneDay: TimeInterval = 24 * 60 * 60
            let needsReconcile = trigger == .manual || syncState.lastTrashReconcileAt == nil ||
                                 Date().timeIntervalSince(syncState.lastTrashReconcileAt ?? .distantPast) > oneDay

            if needsReconcile {
                do {
                    let serverTrashIds = try await apiClient.getTrashIds()
                    let serverTrashSet = Set(serverTrashIds)

                    let localTrashedPredicate = #Predicate<CachedAsset> { $0.isTrashed == true }
                    let localTrashed = try modelContext.fetch(FetchDescriptor(predicate: localTrashedPredicate))

                    // Fehlt im Server-Papierkorb — das allein beweist noch keine
                    // endgültige Löschung, siehe `DeletionReconciler.purgeVerdict`.
                    // Jeder Kandidat wird einzeln bestätigt, mit demselben Deckel wie
                    // die Löschabgleichung darüber.
                    let purgeCandidates = localTrashed.filter { !serverTrashSet.contains($0.assetId) }
                    var restoredFromPurge: [String] = []
                    var unverifiedPurgeCount = 0
                    let purgeCap = 500
                    let purgeBacklog = purgeCandidates.count > purgeCap
                    if purgeBacklog {
                        AppLogger.sync.warning("Trash reconcile: \(purgeCandidates.count) Kandidaten — in diesem Lauf werden \(purgeCap) geprüft")
                    }

                    for local in purgeCandidates.prefix(purgeCap) {
                        if Task.isCancelled { break }
                        let verdict: DeletionReconciler.PurgeVerdict
                        do {
                            verdict = DeletionReconciler.purgeVerdict(
                                serverState: try await apiClient.fetchAssetServerState(id: local.assetId)
                            )
                        } catch is CancellationError {
                            break
                        } catch let urlError as URLError where urlError.code == .cancelled {
                            break
                        } catch {
                            unverifiedPurgeCount += 1 // vorübergehender Fehler — unangetastet lassen
                            continue
                        }
                        switch verdict {
                        case .purge:
                            purgedTrashIds.append(local.assetId)
                            modelContext.delete(local)
                        case .restore:
                            local.isTrashed = false
                            restoredFromPurge.append(local.assetId)
                        case .keep:
                            break
                        }
                    }

                    if !purgedTrashIds.isEmpty || !restoredFromPurge.isEmpty {
                        try modelContext.save()
                        modelContext.rollback()
                        let gridIndex = self.gridIndex
                        let albumMembership = self.albumMembership
                        let purgedSnapshot = purgedTrashIds
                        let restoredSnapshot = restoredFromPurge
                        await Task.detached(priority: .userInitiated) {
                            gridIndex.delete(ids: purgedSnapshot)
                            albumMembership.removeAssets(ids: purgedSnapshot)
                            gridIndex.unmarkTrashed(ids: restoredSnapshot)
                        }.value
                        restoredIds.append(contentsOf: restoredFromPurge)
                        AppLogger.sync.info("Trash reconcile: \(purgedTrashIds.count) endgültig gelöscht entfernt, \(restoredFromPurge.count) wiederhergestellt, \(unverifiedPurgeCount) ungeprüft (von \(purgeCandidates.count) Kandidaten)")
                    }
                    // Bei vollem Deckel den Zeitstempel **nicht** setzen: Sonst zöge
                    // sich das Leeren eines großen Papierkorbs über Wochen hin, weil
                    // dieser Abgleich nur alle 24 h läuft. So holt ihn der nächste
                    // Sync sofort wieder ein, bis der Rückstand abgetragen ist.
                    if !purgeBacklog {
                        syncState.lastTrashReconcileAt = Date()
                    }
                    try modelContext.save()
                } catch {
                    // Non-fatal: trash reconciliation failure should not fail the whole sync
                    AppLogger.sync.warning("Trash reconciliation failed (non-fatal): \(error)")
                }
            }

            // Finalize. Bezugspunkt ist der Beginn des Laufs — siehe `nextCheckpoint`.
            let checkpoint = Self.nextCheckpoint(runStartedAt: startTime)
            syncState.lastSyncTimestamp = checkpoint
            self.lastSyncDate = checkpoint
            syncState.totalAssetCount = serverTotal
            syncState.lastSyncDuration = Date().timeIntervalSince(startTime)
            syncState.syncTransport = .polling
            try modelContext.save()

            let duration = String(format: "%.1f", syncState.lastSyncDuration)
            let updatedCount = updatedIds.count
            let totalChanged = updatedCount + deletedIds.count + restoredIds.count + purgedTrashIds.count
            if totalChanged > 0 {
                syncStatus = "Synced \(totalChanged) changes (\(duration)s)"
            } else {
                syncStatus = "Up to date (\(duration)s)"
            }
            currentTransport = .polling
            if totalChanged > 0 {
                AppLogger.sync.info("Delta sync: +\(updatedCount) updated of \(processedCount) checked, -\(deletedIds.count) deleted, +\(restoredIds.count) restored, \(purgedTrashIds.count) trash-purged in \(duration)s [trigger=\(trigger.rawValue)]")
            } else {
                AppLogger.sync.debug("Delta sync: no changes in \(duration)s (\(processedCount) checked) [trigger=\(trigger.rawValue)]")
            }

            let changedIds = Array(updatedIds.union(Set(deletedIds)).union(Set(restoredIds)).union(Set(purgedTrashIds)))
            postChangedNotification(ids: changedIds)

            // --- Local File Cache: post-sync housekeeping (low-priority background task) ---
            let cacheDays = AppEnvironment.defaults.integer(forKey: "localFileCacheDays")
            let capturedContainer = modelContext.container
            let capturedClient = apiClient
            Task.detached(priority: .background) {
                // 1. Evict expired + trashed files
                await LocalFileCacheManager.shared.evictExpired(container: capturedContainer, cacheDays: cacheDays)
                // 2. Evict deleted/trashed assets from this sync run
                let evictIds = Array(Set(deletedIds).union(Set(purgedTrashIds)))
                if !evictIds.isEmpty {
                    await LocalFileCacheManager.shared.evict(ids: evictIds, container: capturedContainer)
                }
                // 3. Download pending assets (only if cache is enabled)
                if cacheDays > 0 {
                    await LocalFileCacheManager.shared.downloadPendingAssets(
                        container: capturedContainer,
                        apiClient: capturedClient,
                        cacheDays: cacheDays
                    )
                }
                // 4. Download offline albums
                await OfflineDownloadManager.shared.syncOfflineAlbums(
                    container: capturedContainer,
                    apiClient: capturedClient
                )
            }
            isSilentBackground = false
            return SyncRunResult(changedCount: changedIds.count, transport: .polling)

        } catch {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                AppLogger.sync.debug("Delta sync cancelled (likely due to overlapping trigger)")
                isSilentBackground = false
                return SyncRunResult(changedCount: 0, transport: .polling)
            }
            syncError = "Sync failed: \(error.localizedDescription)"
            syncStatus = "Sync error"
            AppLogger.sync.error("Delta sync error: \(error)")
            isSilentBackground = false
            return SyncRunResult(changedCount: 0, transport: .polling)
        }
    }

    // MARK: - Stream-Based Delta Sync

    /// Sync via Immich Sync Stream API — more efficient than polling.
    /// All heavy work (network + SwiftData) runs off main actor via nonisolated function.
    /// Holt die EXIF-Zeilen einmal neu, damit die Maße im Grid-Index die
    /// EXIF-Orientierung tragen (siehe ``ExifOrientation``).
    ///
    /// Aufgebaut wie der Checksum-Nachlauf: Marke fällt erst nach einem erfolgreichen
    /// Replay, jeder Fehlschlag zählt gegen ein Budget, und ein Server ohne
    /// `DELETE /api/sync/ack` beendet die Sache sofort — dort liesse sich der
    /// Checkpoint nie zurücksetzen, ein Wiederholen wäre zwecklos.
    private func runOrientationBackfill(syncState: SyncState, client: SyncStreamClient) async {
        let gridIndex = self.gridIndex
        let state = await Task.detached(priority: .utility) {
            gridIndex.orientationColumnComplete()
        }.value
        switch state {
        case true:
            await Task.detached(priority: .utility) {
                gridIndex.clearOrientationBackfillPending()
            }.value
            AppLogger.sync.info("Orientierungs-Nachlauf: Spalte bereits vollständig — kein Replay nötig")
        case false:
            var resetGelungen = false
            do {
                try await client.deleteAcks(types: ["AssetExifV1"])
                resetGelungen = true
                AppLogger.sync.info("Orientierungs-Nachlauf: EXIF-Checkpoint zurückgesetzt, Replay startet")
            } catch SyncStreamError.ackFailed(404), SyncStreamError.ackFailed(405) {
                await Task.detached(priority: .utility) {
                    gridIndex.clearOrientationBackfillPending()
                }.value
                AppLogger.sync.info("Server kennt DELETE /sync/ack nicht — Orientierungs-Nachlauf entfällt")
            } catch {
                let grund = markFallbackReason(error: error, syncState: syncState)
                let versuche = await Task.detached(priority: .utility) {
                    let count = gridIndex.registerOrientationBackfillFailure()
                    if count >= GridIndexStore.orientationBackfillMaxAttempts {
                        gridIndex.clearOrientationBackfillPending()
                    }
                    return count
                }.value
                if versuche >= GridIndexStore.orientationBackfillMaxAttempts {
                    AppLogger.sync.warning("Orientierungs-Nachlauf: \(versuche). Fehlschlag beim Checkpoint-Reset (\(grund)) — Budget aufgebraucht, Marke fällt: \(error)")
                } else {
                    AppLogger.sync.error("Orientierungs-Nachlauf: Checkpoint-Reset fehlgeschlagen (\(grund), Versuch \(versuche)/\(GridIndexStore.orientationBackfillMaxAttempts)): \(error)")
                }
            }

            guard resetGelungen else { return }
            do {
                _ = try await performStreamDeltaSync(syncState: syncState, client: client)
                await Task.detached(priority: .utility) {
                    gridIndex.clearOrientationBackfillPending()
                }.value
                AppLogger.sync.info("Orientierungs-Nachlauf abgeschlossen")
            } catch {
                let grund = markFallbackReason(error: error, syncState: syncState)
                let versuche = await Task.detached(priority: .utility) {
                    let count = gridIndex.registerOrientationBackfillFailure()
                    if count >= GridIndexStore.orientationBackfillMaxAttempts {
                        gridIndex.clearOrientationBackfillPending()
                    }
                    return count
                }.value
                if versuche >= GridIndexStore.orientationBackfillMaxAttempts {
                    AppLogger.sync.warning("Orientierungs-Nachlauf: \(versuche). Fehlschlag beim Replay (\(grund)) — Budget aufgebraucht, Marke fällt: \(error)")
                } else {
                    AppLogger.sync.error("Orientierungs-Nachlauf: Replay fehlgeschlagen (\(grund), Versuch \(versuche)/\(GridIndexStore.orientationBackfillMaxAttempts)): \(error)")
                }
            }
        case nil:
            break  // Index nicht lesbar — nächster Sync fragt erneut.
        }
    }

    private func performStreamDeltaSync(
        syncState: SyncState,
        client: SyncStreamClient,
        trigger: SyncTrigger = .launch
    ) async throws -> SyncRunResult {
        syncIsStreaming = true
        syncError = nil
        syncStatus = "Streaming changes…"
        defer { syncIsStreaming = false }
        let startTime = Date()

        // Capture everything needed as Sendable values BEFORE going off-main
        let container = modelContext.container
        let apiClient = self.apiClient
        let gridIndex = self.gridIndex
        let albumMembership = self.albumMembership

        // Fortschritt für den EXIF-Erstlauf: nur sichtbar, wenn der Server
        // massenhaft EXIF ausspielt (erster Lauf nach Einführung des Typs).
        let showExifProgress: @Sendable (Int, Int?) -> Void = { [weak self] applied, total in
            Task { @MainActor in
                guard let self else { return }
                if let total {
                    self.syncStatus = "EXIF-Abgleich: \(applied) von \(total)…"
                } else {
                    self.syncStatus = "EXIF-Abgleich: \(applied)…"
                }
            }
        }

        // Run EVERYTHING (network + SwiftData) off the main actor
        let run = await Task.detached(priority: .userInitiated) {
            () -> (upserts: Int, deletes: Int, deletedIds: [String], changedIds: [String], metadataIds: [String], exifApplied: Int, error: (any Error)?) in

            // `changed`: Asset-Upserts/Deletes/Edits — rendertes Bild kann sich geändert
            // haben, gehört vor die Cache-Invalidierung. `metadataChanged`: reine
            // EXIF-Änderungen (GPS, Ort, Kamera…) — ändern nie das gerenderte Bild,
            // siehe `postChangedNotification`.
            var changed = Set<String>()
            var metadataChanged = Set<String>()
            var upserts = 0
            var deletedIds: [String] = []
            var exifApplied = 0
            var exifRetry: [SyncAssetExif] = []
            var exifTotal: Int?
            // Finding 5: Statistik-Endpunkt nur einmal versuchen — sonst blockiert ein
            // dauerhaft fehlschlagender Abruf jeden Batch mit ≥2500 EXIF-Zeilen erneut.
            var exifTotalAttempted = false
            // Finding 4: IDs, die in irgendeinem Batch bereits erfolgreich gematcht
            // wurden. Ein Nachzügler für dieselbe ID aus einem früheren Batch ist dann
            // veraltet — ein späterer Batch hat schon frischeres EXIF geschrieben.
            var matchedExifIds = Set<String>()

            // Finding 2: Der Sync Stream ackt pro Batch serverseitig — Nachzügler aus
            // bereits geackten Batches kommen nie wieder, egal ob der Lauf danach noch
            // regulär endet oder abbricht. Deshalb muss dieser Drain von BEIDEN Pfaden
            // aus laufen (regulärem Ende und catch), als kleiner Helfer statt Duplikat.
            func drainExifRetry() throws {
                guard !exifRetry.isEmpty else { return }
                // Finding 4: Stale Nachzügler verwerfen — für diese ID kam in einem
                // späteren Batch schon frisches EXIF an, die alte Zeile wäre ein
                // Rückschritt.
                let pending = exifRetry.filter { !matchedExifIds.contains($0.assetId) }
                exifRetry.removeAll()
                guard !pending.isEmpty else { return }
                let retry = try applySyncExifResults(pending, container: container)
                gridIndex.updateExifFromSync(retry.matched)
                metadataChanged.formUnion(retry.changedIds)
                exifApplied += retry.matched.count
                if !retry.unmatched.isEmpty {
                    // EXIF-Zeilen, deren Asset-Zeile nicht dekodierbar war, sind geackt
                    // und kommen nicht wieder — exifCheckedAt bleibt NULL, die manuelle
                    // EXIF-Reparatur findet sie.
                    AppLogger.sync.info("\(retry.unmatched.count) EXIF-Zeilen ohne lokales Asset verworfen (vermutlich gesperrt)")
                }
            }

            do {
            // AssetsV1 lehnt der Server seit v3.1 mit HTTP 400 ab
            // ("SyncRequestType.AssetsV1 is deprecated, use SyncRequestType.AssetsV2 instead").
            // `AssetEditsV1`: Bearbeitungen aus Web und Telefon — ohne sie zeigte das
            // Raster dort gedrehte oder beschnittene Fotos im Originalzustand, bis man
            // sie einzeln öffnete (siehe EditedAssetsStore).
            try await client.sync(types: ["AssetsV2", "AssetExifsV1", "AssetEditsV1"]) { batch in
                // Bearbeitungen: Vermerke speichern, Markierungen setzen bzw. entfernen.
                // Beides ändert, welche Fassung die Bild-URLs holen — also `changed`,
                // damit die gecachten Thumbnails fallen.
                if !batch.edits.isEmpty || !batch.editDeletes.isEmpty {
                    let edits = try applySyncEditResults(
                        upserts: batch.edits,
                        deletedEditIds: batch.editDeletes,
                        container: container
                    )
                    EditedAssetsStore.shared.mark(contentsOf: edits.marked)
                    for assetId in edits.unmarked { EditedAssetsStore.shared.unmark(assetId) }
                    changed.formUnion(edits.marked)
                    changed.formUnion(edits.unmarked)
                    if !edits.marked.isEmpty || !edits.unmarked.isEmpty {
                        AppLogger.sync.info("Bearbeitungen aus dem Stream: \(edits.marked.count) markiert, \(edits.unmarked.count) zurückgenommen")
                    }
                }

                // Assets (Upserts + Deletes) — bestehende Logik, jetzt je Batch.
                if !batch.upserted.isEmpty || !batch.deleted.isEmpty {
                    let counts = try applySyncStreamResults(
                        upserted: batch.upserted,
                        deleted: batch.deleted,
                        container: container,
                        gridIndex: gridIndex,
                        albumMembership: albumMembership
                    )
                    upserts += counts.0
                    deletedIds.append(contentsOf: batch.deleted)
                    changed.formUnion(counts.1)
                }

                // EXIF aus dem Stream — ersetzt den früheren Nachzug (exifCatchUp).
                if !batch.exifs.isEmpty {
                    // Ein überwiegend aus EXIF bestehender Batch heißt Massen-Replay
                    // (Erstlauf des Typs) → einmalig den Nenner fürs „von N" holen.
                    // Bewusst nicht == batchSize: Batches können Typen mischen.
                    if !exifTotalAttempted, batch.exifs.count >= 2500 {
                        exifTotalAttempted = true
                        exifTotal = try? await apiClient.getAssetStatistics().total
                    }
                    let result = try applySyncExifResults(batch.exifs, container: container)
                    gridIndex.updateExifFromSync(result.matched)
                    // EXIF-only: ändert kein gerendertes Bild, siehe metadataChanged
                    // oben. Nicht in `changed` — sonst würde das Grid EXIF-Zeilen als
                    // Cache-invalidierende Änderung behandeln.
                    metadataChanged.formUnion(result.changedIds)
                    matchedExifIds.formUnion(result.matched.map(\.assetId))
                    exifRetry.append(contentsOf: result.unmatched)
                    exifApplied += result.matched.count
                    if exifTotal != nil {
                        showExifProgress(exifApplied, exifTotal)
                    }
                }
            }

            // Nachzügler: EXIF-Zeilen, deren Asset erst in einem späteren Batch
            // ankam, jetzt genau einmal erneut versuchen. Was dann noch ohne
            // Asset ist, wurde absichtlich nie gespeichert (gesperrt) — die
            // Zeile ist geackt, der Rest wird verworfen.
            try drainExifRetry()
            } catch {
                // Der Sync Stream ackt serverseitig pro Batch — bereits quittierte
                // Batches kommen nie wieder, egal ob ein späterer Batch abbricht.
                // Ohne diesen Zweig blieben ihre Änderungen zwar in SwiftData/
                // GridIndex persistiert, aber das Grid würde nie benachrichtigt
                // und bliebe bis zu einer unabhängigen Änderung oder einem
                // Neustart veraltet. Deshalb Fehler + bisherige changedIds
                // gemeinsam zurückgeben, statt hier zu werfen.
                //
                // Finding 2: Auch hier muss der EXIF-Nachzug laufen — dieselbe
                // Begründung wie oben gilt genauso für einen abgebrochenen Lauf.
                // Ein Fehler im Drain selbst darf aber nicht den eigentlichen
                // Abbruchgrund verschlucken, deshalb separat gefangen und nur geloggt.
                do {
                    try drainExifRetry()
                } catch let drainError {
                    AppLogger.sync.warning("EXIF-Nachzügler-Drain nach Abbruch fehlgeschlagen: \(drainError)")
                }
                let metadataOnly = Array(metadataChanged.subtracting(changed))
                return (upserts, deletedIds.count, deletedIds, Array(changed), metadataOnly, exifApplied, error)
            }

            let metadataOnly = Array(metadataChanged.subtracting(changed))
            return (upserts, deletedIds.count, deletedIds, Array(changed), metadataOnly, exifApplied, nil)
        }.value

        if let runError = run.error {
            postChangedNotification(ids: run.changedIds, metadataIds: run.metadataIds)
            throw runError
        }

        // Back on main actor — only lightweight UI state updates
        // Der Stream quittiert serverseitig; dieser Zeitstempel ist trotzdem der
        // Cursor, den ein späterer Rückfall aufs Polling benutzt (`performDeltaSync`
        // liest ihn als `lastSync`). Also derselbe Bezugspunkt wie dort.
        let checkpoint = Self.nextCheckpoint(runStartedAt: startTime)
        syncState.lastSyncTimestamp = checkpoint
        self.lastSyncDate = checkpoint
        syncState.lastSyncDuration = Date().timeIntervalSince(startTime)
        syncState.lastSuccessfulStreamAt = Date()
        syncState.syncTransport = .stream
        syncState.serverSupportsStream = true
        syncState.streamAuthAvailable = true
        try modelContext.save()

        let duration = String(format: "%.1f", syncState.lastSyncDuration)
        let total = run.upserts + run.deletes + run.exifApplied
        syncProgress = 1.0
        if total > 0 {
            syncStatus = "Stream sync: \(run.upserts) updated, \(run.deletes) deleted, \(run.exifApplied) EXIF (\(duration)s)"
        } else {
            syncStatus = "Up to date via stream (\(duration)s)"
        }
        currentTransport = .stream
        AppLogger.sync.info("Stream sync: \(run.upserts) upserts, \(run.deletes) deletes, \(run.exifApplied) EXIF in \(duration)s")
        postChangedNotification(ids: run.changedIds, metadataIds: run.metadataIds)

        if Self.shouldRunAuxiliarySync(
            trigger: trigger,
            streamChangedCount: total + run.changedIds.count,
            lastAuxiliarySyncAt: lastAuxiliarySyncAt
        ) {
            lastAuxiliarySyncAt = Date()

            // Albums are not part of the AssetsV1 stream — mirror them here so album
            // changes made in web (create/rename/delete/add assets) appear without
            // relying on the polling fallback. Non-fatal on error.
            do {
                try await syncAlbumsToCache()
            } catch {
                AppLogger.sync.warning("Album sync after stream failed (non-fatal): \(error)")
            }

            // Stacks are also independent of stream sync — sync them here.
            await syncStacksToCache()

            // --- Local File Cache: post-sync housekeeping (low-priority background task) ---
            // IMPORTANT: This block must mirror the identical block in performDeltaSync.
            // Without it, the file cache is never populated when stream sync is active,
            // because the polling path (which had the cache triggering) is never reached.
            let cacheDays = AppEnvironment.defaults.integer(forKey: "localFileCacheDays")
            let capturedContainer = modelContext.container
            let capturedClient = apiClient
            Task.detached(priority: .background) {
                // 1. Evict expired files
                await LocalFileCacheManager.shared.evictExpired(container: capturedContainer, cacheDays: cacheDays)
                // 1b. Evict permanently deleted assets from this stream run
                if !run.deletedIds.isEmpty {
                    await LocalFileCacheManager.shared.evict(ids: run.deletedIds, container: capturedContainer)
                }
                // 2. Download pending assets (only if cache is enabled)
                if cacheDays > 0 {
                    await LocalFileCacheManager.shared.downloadPendingAssets(
                        container: capturedContainer,
                        apiClient: capturedClient,
                        cacheDays: cacheDays
                    )
                }
                // 3. Download offline albums
                await OfflineDownloadManager.shared.syncOfflineAlbums(
                    container: capturedContainer,
                    apiClient: capturedClient
                )
            }
        }

        return SyncRunResult(changedCount: run.changedIds.count, transport: .stream)
    }
}
