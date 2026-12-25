import Foundation
import Photos
import SwiftData

extension ApplePhotosSyncManager {
    func runSync(
        forceFullSync: Bool,
        recentDays: Int?,
        selectedLocalIdentifiers: Set<String>?,
        advanceBaseline: Bool,
        verwerfen: [ApplePhotoVerwerfKandidat] = [],
        origin: String
    ) async -> ApplePhotosLaufErgebnis? {
        let state = fetchOrCreateState()
        guard !state.isRunning else {
            AppLogger.upload.info("AppleSync: Lauf aus \(origin) übersprungen — Sync läuft bereits")
            return nil
        }

        AppLogger.upload.info("AppleSync: Lauf gestartet aus \(origin) (forceFullSync=\(forceFullSync), recentDays=\(recentDays.map(String.init) ?? "—"), selected=\(selectedLocalIdentifiers?.count ?? 0))")

        state.isRunning = true
        state.lastAttemptAt = Date()
        state.lastError = nil
        anhaltenAngefordert = false
        abbruchAngefordert = false
        saveState()
        notifyProgress(state)

        do {
            let authorized = await ensurePhotoAuthorization()
            guard authorized else { throw ApplePhotosSyncError.authorizationDenied }

            let candidateLoadResult: CandidateLoadResult
            let mappings: [String: ApplePhotosAssetMapping]
            if let selectedLocalIdentifiers {
                (candidateLoadResult, mappings) = await loadCandidates(localIdentifiers: selectedLocalIdentifiers)
            } else {
                (candidateLoadResult, mappings) = await loadCandidates(
                    forceFullSync: forceFullSync,
                    lastSuccessfulSyncAt: state.lastSuccessfulSyncAt,
                    recentDays: recentDays
                )
            }
            let candidates = selectedLocalIdentifiers.map { ids in
                candidateLoadResult.candidates.filter { ids.contains($0.localIdentifier) }
            } ?? candidateLoadResult.candidates
            state.lastRunWindowAssetCount = candidateLoadResult.totalWindowAssets
            state.lastRunScannedCount = candidates.count
            state.lastRunSkippedByMappingCount = candidateLoadResult.skippedByMappingCount
            state.lastRunAlreadyPresentCount = 0
            state.lastRunEnqueuedCount = 0
            state.lastRunRetriedCount = 0
            state.lastRunFailedCount = 0
            refreshPendingFailureCount(state)
            saveState()
            notifyProgress(state)

            let runDirectory = FileManager.default.temporaryDirectory
                .appending(path: "app-photos-sync")
                .appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: runDirectory) }

            let retryCandidates = selectedLocalIdentifiers.map { ids in
                loadFailureCandidates(now: Date(), onlyDue: false, deleteMissing: true)
                    .filter { ids.contains($0.localIdentifier) }
            } ?? loadFailureCandidates(now: Date(), onlyDue: true, deleteMissing: true)

            // Build a local filename→[assetId] index from the already-synced SwiftData cache.
            // This replaces the previous per-asset HTTP call to searchByOriginalFilename()
            // which was making up to 77k network requests and silently stalling the sync.
            // Nur nötig, wenn ungemappte Kandidaten dabei sind — der Fetch materialisiert
            // sonst umsonst die gesamte CachedAsset-Tabelle.
            let localIndex = (retryCandidates + candidates).contains(where: { !$0.hasMapping })
                ? await buildLocalFilenameIndex() : [:]
            state.lastRunRetriedCount = retryCandidates.count
            if !retryCandidates.isEmpty {
                AppLogger.upload.info("AppleSync: retrying \(retryCandidates.count) persisted failure(s), queued ahead of normal candidates")
            }

            var newlyMappedLocalIdentifiers = Set<String>()
            var syncedImmichIdByLocalId: [String: String] = [:]
            let nachGroesse: ([ApplePhotoCandidate]) -> [ApplePhotoCandidate] = {
                Self.kleinsteZuerst($0, groesse: \.resourceFileSize, istVideo: { $0.asset.mediaType == .video })
            }
            let laufKandidaten = Self.laufReihenfolge(
                wiederholungen: nachGroesse(retryCandidates),
                kandidaten: nachGroesse(candidates),
                id: \.localIdentifier
            )
            if !laufKandidaten.isEmpty {
                struct MainActorValueBox<Value>: @unchecked Sendable { let value: Value }
                let mappingsBox = MainActorValueBox(value: mappings)
                try await withThrowingTaskGroup(of: (ApplePhotoCandidate, ApplePhotoProcessResult).self) { group in
                    var iterator = laufKandidaten.makeIterator()
                    for _ in 0..<self.uploadManager.maxConcurrent {
                        if !self.anhaltenAngefordert && !Task.isCancelled, let candidate = iterator.next() {
                            group.addTask { @MainActor in
                                if Task.isCancelled || self.abbruchAngefordert {
                                    return (candidate, .abgebrochen)
                                }
                                let result = await self.processCandidate(
                                    candidate,
                                    localIndex: localIndex,
                                    mappings: mappingsBox.value,
                                    runDirectory: runDirectory
                                )
                                return (candidate, result)
                            }
                        }
                    }
                    while let (candidate, result) = try await group.next() {
                        if let immichId = self.apply(result: result, for: candidate, to: state) {
                            newlyMappedLocalIdentifiers.insert(candidate.localIdentifier)
                            syncedImmichIdByLocalId[candidate.localIdentifier] = immichId
                        }
                        if !self.anhaltenAngefordert && !Task.isCancelled, let nextCandidate = iterator.next() {
                            group.addTask { @MainActor in
                                if Task.isCancelled || self.abbruchAngefordert {
                                    return (nextCandidate, .abgebrochen)
                                }
                                let result = await self.processCandidate(
                                    nextCandidate,
                                    localIndex: localIndex,
                                    mappings: mappingsBox.value,
                                    runDirectory: runDirectory
                                )
                                return (nextCandidate, result)
                            }
                        }
                    }
                }
            }

            if !syncedImmichIdByLocalId.isEmpty && !abbruchAngefordert {
                await propagateToPairedAlbums(syncedImmichIdByLocalId: syncedImmichIdByLocalId)
            }

            let angehalten = anhaltenAngefordert
            anhaltenAngefordert = false
            abbruchAngefordert = false
            // Angehalten deckt den Zeitraum nicht ab — die Baseline bleibt stehen.
            if advanceBaseline, !angehalten {
                state.lastSuccessfulSyncAt = Date()
            }
            if angehalten {
                AppLogger.upload.info("AppleSync: Lauf angehalten — \(state.lastRunEnqueuedCount) hochgeladen, \(state.lastRunAlreadyPresentCount) vorhanden, \(state.lastRunFailedCount) fehlgeschlagen")
            }
            state.isRunning = false
            if state.lastRunEnqueuedCount > 0 {
                cachedFilenameIndex = nil
            }
            refreshPendingFailureCount(state)
            saveState()
            notifyProgress(state)

            // Nur hier, am Ende eines durchgelaufenen oder bewusst angehaltenen Laufs,
            // wird gelöscht — auch das Verwerfen abgewählter Fotos. Beim Anhalten ist
            // jedes neu gemappte Foto fertig hochgeladen und wird ohnehin byte-genau
            // geprüft; Fehler oder ein beendetes Programm erreichen diese Zeile nie,
            // dafür bleiben Verworfene vorgemerkt.
            let löschung = await ApplePhotoDeletionService(modelContext: modelContext, apiClient: apiClient)
                .considerDeletion(
                    newlyMappedLocalIdentifiers: newlyMappedLocalIdentifiers,
                    verwerfen: verwerfen
                )
            // Auch bei abgelehnter macOS-Rückfrage: Sonst fragte jeder weitere Lauf erneut.
            vormerkung.entferne(Set(verwerfen.map(\.localIdentifier)))
            return ApplePhotosLaufErgebnis(angehalten: angehalten, löschung: löschung)
        } catch {
            anhaltenAngefordert = false
            abbruchAngefordert = false
            state.lastError = error.localizedDescription
            state.isRunning = false
            if state.lastRunEnqueuedCount > 0 {
                cachedFilenameIndex = nil
            }
            refreshPendingFailureCount(state)
            saveState()
            notifyProgress(state)
            return nil
        }
    }

    private func processCandidate(
        _ candidate: ApplePhotoCandidate,
        localIndex: [String: [(id: String, createdAt: String)]],
        mappings: [String: ApplePhotosAssetMapping],
        runDirectory: URL
    ) async -> ApplePhotoProcessResult {
        let existingMapping = mappings[candidate.localIdentifier]
        let hasExistingMapping = existingMapping != nil
        let previousMainAssetId = existingMapping?.immichAssetId

        // Legacy mappings created before we tracked modification dates should
        // not be treated as edited assets immediately. Seed the timestamp once
        // and only re-upload on a future real modification.
        if let existingMapping, existingMapping.lastKnownModificationDate == nil {
            existingMapping.lastKnownModificationDate = candidate.modificationDate ?? candidate.creationDate
            existingMapping.lastUploadedFileSize = existingMapping.lastUploadedFileSize ?? candidate.resourceFileSize
            if candidate.isRetry {
                removeFailure(localIdentifier: candidate.localIdentifier)
            }
            AppLogger.upload.debug("AppleSync: seeded missing modification date for existing mapping \(candidate.originalFilename)")
            return .skippedMappingSeeded
        }

        // Pre-check: look up by filename + date in local SwiftData cache (zero network cost).
        // Only use this for unmapped assets. If the asset already has a mapping and
        // became a candidate again, it means Apple Photos reports a newer modification,
        // so we intentionally upload the edited version as a new Immich asset.
        if let createdAt = candidate.creationDate,
           !hasExistingMapping,
           let existingId = findInLocalIndex(localIndex, filename: candidate.originalFilename, localIdentifier: candidate.localIdentifier, createdAt: createdAt) {
            AppLogger.upload.debug("AppleSync: local match for \(candidate.originalFilename) → \(existingId), skipping upload")
            upsertMapping(
                localIdentifier: candidate.localIdentifier,
                immichAssetId: existingId,
                modificationDate: candidate.modificationDate ?? candidate.creationDate,
                fileSize: candidate.resourceFileSize,
                existingMappings: mappings,
                saveImmediately: false
            )
            if candidate.isRetry {
                removeFailure(localIdentifier: candidate.localIdentifier)
            }
            if candidate.asset.isFavorite {
                try? await apiClient.toggleFavorite(assetId: existingId, isFavorite: true)
                GridIndexStore.shared.updateFavorite(id: existingId, isFavorite: true)
            }
            return .alreadyPresent(existingId)
        }

        for attempt in 0..<maxPerAssetAttempts {
            var exportedURL: URL?
            do {
                exportedURL = try await export(asset: candidate.asset, into: runDirectory)
                if abbruchAngefordert { throw CancellationError() }

                // Live Photo handling: upload paired video first, then link it.
                // If the video keeps failing, continue with an image-only upload and
                // log the paired-video failure separately.
                var livePhotoVideoId: String? = nil
                if let pairedVideoResource = livePhotoPairedVideoResource(for: candidate.asset) {
                    let liveVideoLocalIdentifier = candidate.localIdentifier + "/live-video"
                    if let existingLiveVideo = mappings[liveVideoLocalIdentifier]?.immichAssetId {
                        livePhotoVideoId = existingLiveVideo
                        AppLogger.upload.debug("AppleSync: reusing mapped Live Photo video for \(candidate.originalFilename) → \(existingLiveVideo)")
                    } else {
                        do {
                            let videoURL = try await exportResource(pairedVideoResource, asset: candidate.asset, into: runDirectory)
                            defer { try? FileManager.default.removeItem(at: videoURL) }
                            let videoAssetId = try await uploadApplePhoto(url: videoURL, localIdentifier: liveVideoLocalIdentifier)
                            livePhotoVideoId = videoAssetId
                            upsertMapping(
                                localIdentifier: liveVideoLocalIdentifier,
                                immichAssetId: videoAssetId,
                                modificationDate: candidate.modificationDate ?? candidate.creationDate,
                                fileSize: nil,
                                existingMappings: mappings
                            )
                            AppLogger.upload.info("AppleSync: uploaded Live Photo video for \(candidate.originalFilename) → \(videoAssetId)")
                        } catch {
                            AppLogger.upload.warning("AppleSync: Live Photo video upload failed for \(candidate.originalFilename): \(error.localizedDescription)")
                        }
                    }
                }

                // RAW companion handling: upload paired RAW (DNG) if asset is RAW+HEIC/JPEG
                var rawAssetId: String? = nil
                if let rawResource = pairedRawResource(for: candidate.asset) {
                    let rawLocalIdentifier = candidate.localIdentifier + "/raw"
                    if let existingRaw = mappings[rawLocalIdentifier]?.immichAssetId {
                        rawAssetId = existingRaw
                        AppLogger.upload.debug("AppleSync: reusing mapped RAW companion for \(candidate.originalFilename) → \(existingRaw)")
                    } else if let previousMainAssetId = mappings[candidate.localIdentifier]?.immichAssetId {
                        // Migration: If the asset was previously synced before RAW+HEIC splitting,
                        // the existing mapping is the DNG that was uploaded first.
                        rawAssetId = previousMainAssetId
                        upsertMapping(
                            localIdentifier: rawLocalIdentifier,
                            immichAssetId: previousMainAssetId,
                            modificationDate: candidate.modificationDate ?? candidate.creationDate,
                            fileSize: ApplePhotosSyncManager.resourceFileSize(rawResource),
                            existingMappings: mappings
                        )
                        AppLogger.upload.info("AppleSync: migrated previously uploaded DNG as RAW companion for \(candidate.originalFilename) → \(previousMainAssetId)")
                    } else {
                        do {
                            let rawURL = try await exportResource(rawResource, asset: candidate.asset, into: runDirectory)
                            defer { try? FileManager.default.removeItem(at: rawURL) }
                            let uploadedRawId = try await uploadApplePhoto(url: rawURL, localIdentifier: rawLocalIdentifier)
                            rawAssetId = uploadedRawId
                            upsertMapping(
                                localIdentifier: rawLocalIdentifier,
                                immichAssetId: uploadedRawId,
                                modificationDate: candidate.modificationDate ?? candidate.creationDate,
                                fileSize: ApplePhotosSyncManager.resourceFileSize(rawResource),
                                existingMappings: mappings
                            )
                            AppLogger.upload.info("AppleSync: uploaded RAW companion for \(candidate.originalFilename) → \(uploadedRawId)")
                        } catch {
                            AppLogger.upload.warning("AppleSync: RAW companion upload failed for \(candidate.originalFilename): \(error.localizedDescription)")
                        }
                    }
                }

                guard let exportedURL else {
                    throw ApplePhotosSyncError.exportFailed("Missing exported file URL.")
                }
                if abbruchAngefordert { throw CancellationError() }
                let assetId = try await uploadApplePhoto(
                    url: exportedURL,
                    localIdentifier: candidate.localIdentifier,
                    livePhotoVideoId: livePhotoVideoId
                )
                try? FileManager.default.removeItem(at: exportedURL)
                upsertMapping(
                    localIdentifier: candidate.localIdentifier,
                    immichAssetId: assetId,
                    modificationDate: candidate.modificationDate ?? candidate.creationDate,
                    fileSize: candidate.resourceFileSize,
                    existingMappings: mappings,
                    saveImmediately: false
                )

                await stapleNachUpload(
                    assetId: assetId,
                    previousMainAssetId: previousMainAssetId,
                    rawAssetId: rawAssetId,
                    candidate: candidate,
                    mappings: mappings
                )

                if candidate.isRetry {
                    removeFailure(localIdentifier: candidate.localIdentifier)
                }
                if candidate.asset.isFavorite {
                    try? await apiClient.toggleFavorite(assetId: assetId, isFavorite: true)
                    GridIndexStore.shared.updateFavorite(id: assetId, isFavorite: true)
                }
                AppLogger.upload.info("AppleSync: uploaded \(candidate.originalFilename) → \(assetId)")
                return .uploaded(assetId)
            } catch {
                if let exportedURL {
                    try? FileManager.default.removeItem(at: exportedURL)
                }

                if abbruchAngefordert || error is CancellationError {
                    AppLogger.upload.info("AppleSync: \(candidate.originalFilename) abgebrochen")
                    return .abgebrochen
                }

                if attempt < maxPerAssetAttempts - 1 {
                    let delay = perAssetRetryDelays[min(attempt, perAssetRetryDelays.count - 1)]
                    AppLogger.upload.warning("AppleSync: \(candidate.originalFilename) failed on attempt \(attempt + 1)/\(self.maxPerAssetAttempts): \(error.localizedDescription) — retrying in \(Int(delay))s")
                    do {
                        try await Task.sleep(for: .seconds(delay))
                    } catch {
                        return .abgebrochen
                    }
                    if abbruchAngefordert || Task.isCancelled {
                        return .abgebrochen
                    }
                    continue
                }

                let message = error.localizedDescription
                AppLogger.upload.warning("AppleSync: \(candidate.originalFilename) failed permanently for this run: \(message)")
                recordFailure(candidate: candidate, errorMessage: message)
                return .failed(message)
            }
        }

        let fallbackMessage = "Unknown Apple Photos sync failure."
        recordFailure(candidate: candidate, errorMessage: fallbackMessage)
        return .failed(fallbackMessage)
    }

    /// - Returns: Die verknüpfte `immichAssetId`, wenn `candidate.localIdentifier`
    ///   in diesem Lauf neu mit Immich verknüpft wurde (Kandidat für die automatische
    ///   Apple-Photos-Löschung und verknüpfte Alben) — `nil` für reine Metadaten-Seeds oder Fehler.
    @discardableResult
    private func apply(result: ApplePhotoProcessResult, for candidate: ApplePhotoCandidate, to state: ApplePhotosSyncState) -> String? {
        var newMappedImmichId: String? = nil
        switch result {
        case .skippedMappingSeeded:
            state.lastRunSkippedByMappingCount += 1
        case .alreadyPresent(let immichId):
            state.lastRunAlreadyPresentCount += 1
            newMappedImmichId = immichId
        case .uploaded(let immichId):
            state.lastRunEnqueuedCount += 1
            newMappedImmichId = immichId
        case .abgebrochen:
            break
        case .failed(let message):
            state.lastRunFailedCount += 1
            SyncLogStore.shared.append(
                SyncLogEntry(
                    kind: .upload,
                    trigger: "Apple Photos Sync",
                    failedCount: 1,
                    errorMessage: "\(candidate.originalFilename): \(message)"
                )
            )
        }
        if candidate.isRetry || state.lastRunFailedCount > 0 {
            refreshPendingFailureCount(state)
        }
        saveState()
        notifyProgress(state)
        return newMappedImmichId
    }

    /// Nimmt neu gesicherte Fotos automatisch in bereits verknüpfte Immich-Alben
    /// (`SyncPairing`) auf, falls das Foto in Apple Fotos im jeweiligen Album liegt.
    private func propagateToPairedAlbums(syncedImmichIdByLocalId: [String: String]) async {
        let pairings = (try? modelContext.fetch(FetchDescriptor<SyncPairing>())) ?? []
        guard !pairings.isEmpty else { return }

        let appleAlbumIds = pairings.map(\.appleAlbumLocalIdentifier)
        let syncedLocalIds = Set(syncedImmichIdByLocalId.keys)

        let matchedLocalIdsByAlbum: [String: [String]] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var result: [String: [String]] = [:]
                let collections = PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: appleAlbumIds,
                    options: nil
                )
                collections.enumerateObjects { collection, _, _ in
                    var matches: [String] = []
                    PHAsset.fetchAssets(in: collection, options: nil).enumerateObjects { asset, _, _ in
                        if syncedLocalIds.contains(asset.localIdentifier) {
                            matches.append(asset.localIdentifier)
                        }
                    }
                    if !matches.isEmpty {
                        result[collection.localIdentifier] = matches
                    }
                }
                continuation.resume(returning: result)
            }
        }

        guard !matchedLocalIdsByAlbum.isEmpty else { return }
        var didUpdateAlbums = false

        for pairing in pairings {
            guard let matchedLocalIds = matchedLocalIdsByAlbum[pairing.appleAlbumLocalIdentifier] else { continue }
            let immichIds = matchedLocalIds.compactMap { syncedImmichIdByLocalId[$0] }
            guard !immichIds.isEmpty else { continue }
            do {
                try await apiClient.addAssetsToAlbum(albumId: pairing.immichAlbumId, assetIds: immichIds)
                pairing.lastSyncedAt = .now
                didUpdateAlbums = true
                AppLogger.upload.info("AppleSync: automatically added \(immichIds.count) asset(s) to paired album '\(pairing.immichAlbumName)'")
            } catch {
                AppLogger.upload.warning("AppleSync: failed to auto-add assets to paired album '\(pairing.immichAlbumName)': \(error.localizedDescription)")
            }
        }

        if didUpdateAlbums {
            saveState()
            NotificationCenter.default.post(name: .albumsDidChange, object: nil)
        }
    }

    /// Builds a filename → [(assetId, fileCreatedAt)] lookup from the local SQLite grid index
    /// (with fallback to SwiftData `CachedAsset` if the grid index is empty).
    /// Includes trashed assets on purpose so Apple Photos sync does not try to
    /// re-upload items that still exist in Immich's trash.
    func buildLocalFilenameIndex() async -> [String: [(id: String, createdAt: String)]] {
        if let cached = cachedFilenameIndex, Date().timeIntervalSince(cached.builtAt) < 15 {
            return cached.index
        }
        let container = modelContext.container
        let built = await Task.detached(priority: .userInitiated) {
            let fromGrid = GridIndexStore.shared.loadLocalSyncLookup().byFilename
            if !fromGrid.isEmpty {
                return fromGrid
            }
            let backgroundContext = ModelContext(container)
            let cached = (try? backgroundContext.fetch(FetchDescriptor<CachedAsset>())) ?? []
            var index: [String: [(id: String, createdAt: String)]] = [:]
            for asset in cached {
                index[asset.originalFileName, default: []].append((asset.assetId, asset.fileCreatedAt))
            }
            return index
        }.value
        cachedFilenameIndex = (Date(), built)
        return built
    }

    /// Returns the Immich asset ID if the local cache index contains a filename+date match.
    /// Requires a known `createdAt` — without it we cannot safely distinguish assets with
    /// identical filenames (e.g. IMG_0001.HEIC from different devices/years).
    func findInLocalIndex(
        _ index: [String: [(id: String, createdAt: String)]],
        filename: String,
        localIdentifier: String,
        createdAt: Date
    ) -> String? {
        let safeId = localIdentifier.replacingOccurrences(of: "/", with: "_")
        let prefixedFilename = "\(safeId)-\(filename)"
        let entries = (index[filename] ?? []) + (index[prefixedFilename] ?? [])
        guard !entries.isEmpty else { return nil }
        let tolerance: TimeInterval = 60  // 1-minute slack for timezone/rounding differences
        for entry in entries {
            let serverDate = Self.isoFullFormatter.date(from: entry.createdAt)
                ?? Self.isoBasicFormatter.date(from: entry.createdAt)
            if let serverDate, abs(serverDate.timeIntervalSince(createdAt)) <= tolerance {
                return entry.id
            }
        }
        return nil
    }

    /// Schreibt Mapping-Zeitstempel für Metadaten-Bumps fort, damit dieselben
    /// Assets nicht bei jedem Lauf erneut als "geändert" auftauchen.
    /// Wird von `loadCandidates` selbst angewendet — Aufrufer können es nicht vergessen.
    private func applyReseeds(_ reseeds: [ReseedInfo], mappings: [String: ApplePhotosAssetMapping]) {
        guard !reseeds.isEmpty else { return }
        for reseed in reseeds {
            guard let mapping = mappings[reseed.localIdentifier] else { continue }
            mapping.lastKnownModificationDate = reseed.modificationDate
            if let size = reseed.fileSize {
                mapping.lastUploadedFileSize = size
            }
        }
        saveState()
        AppLogger.upload.info("AppleSync: reseeded \(reseeds.count) mapping(s) after metadata-only changes")
    }

    /// - Parameter restrictToLocalIdentifiers: Statt eines Datumsfensters genau diese
    ///   Assets betrachten (z.B. Apples "Zuletzt importiert"-Smart-Album, das nach
    ///   Import- statt Aufnahmedatum geht). Die Mapping- und Ignorier-Filter darunter
    ///   laufen unverändert weiter — anders als bei `loadCandidates(localIdentifiers:)`,
    ///   das für die *explizite* Nutzerauswahl gedacht ist und bewusst nichts überspringt.
    func loadCandidates(
        forceFullSync: Bool,
        lastSuccessfulSyncAt: Date?,
        recentDays: Int?,
        restrictToLocalIdentifiers: Set<String>? = nil
    ) async -> (CandidateLoadResult, [String: ApplePhotosAssetMapping]) {
        // Fetch SwiftData mappings on the main actor, then convert to a plain Sendable dict
        // so we can safely cross the actor boundary into the background DispatchQueue below.
        let mappings = (try? modelContext.fetch(FetchDescriptor<ApplePhotosAssetMapping>())) ?? []
        let mappingByIdentifier = Dictionary(uniqueKeysWithValues: mappings.map { ($0.localIdentifier, $0) })

        // Sendable snapshot — only the fields we need on the background thread.
        let snapshots: [String: MappingSnapshot] = mappingByIdentifier.mapValues {
            MappingSnapshot(
                lastKnownModificationDate: $0.lastKnownModificationDate,
                lastUploadedFileSize: $0.lastUploadedFileSize
            )
        }

        let ignoredIdentifiers = loadIgnoredIdentifiers()
        let excludeScreenshots = AppEnvironment.defaults.bool(forKey: Self.excludeScreenshotsKey)

        let candidateAssets: CandidateLoadResult = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {

                // --- Predicate strategy ---
                //
                // forceFullSync:  no date filter — check every asset against its mapping.
                //
                // Normal sync with a known lastSuccessfulSyncAt:
                //   Filter on `creationDate >= baseline` OR `modificationDate >= baseline`.
                //   • creationDate = reliable "new photo taken/imported recently" signal
                //   • modificationDate = covers edits to already-uploaded photos
                //   Assets that pass the date filter are then checked per-mapping; assets
                //   that have an up-to-date mapping are skipped cheaply before any
                //   PHAssetResource call.
                //
                // First sync (lastSuccessfulSyncAt == nil):
                //   No date predicate — we must consider every asset because we don't yet
                //   know what's on the server.  The local-index pre-check in syncNow()
                //   will skip anything already in Immich without an upload.

                let baseMediaPredicate = NSPredicate(
                    format: "mediaType == %d OR mediaType == %d",
                    PHAssetMediaType.image.rawValue,
                    PHAssetMediaType.video.rawValue
                )

                let fetchPredicate: NSPredicate
                if !forceFullSync, let recentDays, recentDays > 0 {
                    let safeBaseline = Calendar.current.date(byAdding: .day, value: -recentDays, to: Date()) ?? Date()
                    let datePredicate = NSPredicate(
                        format: "creationDate >= %@ OR modificationDate >= %@",
                        safeBaseline as NSDate,
                        safeBaseline as NSDate
                    )
                    fetchPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [baseMediaPredicate, datePredicate])
                } else if !forceFullSync, let since = lastSuccessfulSyncAt {
                    // Continue from the last successful sync, with only a small
                    // overlap to avoid edge cases around the sync timestamp.
                    let safeBaseline = since.addingTimeInterval(-self.deltaSafetyBuffer)
                    let datePredicate = NSPredicate(
                        format: "creationDate >= %@ OR modificationDate >= %@",
                        safeBaseline as NSDate,
                        safeBaseline as NSDate
                    )
                    fetchPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [baseMediaPredicate, datePredicate])
                } else {
                    // First sync or force: no date restriction, but we still need the media-type filter.
                    fetchPredicate = baseMediaPredicate
                }

                let options = PHFetchOptions()
                options.predicate = fetchPredicate
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

                // Eine feste ID-Menge ersetzt nur den *Fetch* — die Filterschleife darunter
                // (ignoriert / Mapping aktuell / Reupload-Entscheidung) bleibt dieselbe.
                // `fetchAssets(withLocalIdentifiers:)` kennt keinen Predicate, deshalb wird
                // der Medientyp hier nachträglich geprüft.
                let results: PHFetchResult<PHAsset>
                if let restrictToLocalIdentifiers {
                    let idOptions = PHFetchOptions()
                    idOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                    results = PHAsset.fetchAssets(withLocalIdentifiers: Array(restrictToLocalIdentifiers), options: idOptions)
                } else {
                    results = PHAsset.fetchAssets(with: options)
                }
                var candidates: [ApplePhotoCandidate] = []
                var skippedByMappingCount = 0
                var ignoredCount = 0
                var reseeds: [ReseedInfo] = []

                results.enumerateObjects { asset, _, _ in
                    // Beim ID-Fetch greift `baseMediaPredicate` nicht (siehe oben).
                    guard asset.mediaType == .image || asset.mediaType == .video else { return }

                    let modified = asset.modificationDate ?? asset.creationDate ?? .distantPast
                    let snapshot = snapshots[asset.localIdentifier]

                    // Dauerhaft ignoriert oder Screenshot-Ausschluss aktiv → noch vor dem Mapping-Check raus.
                    if ignoredIdentifiers.contains(asset.localIdentifier) {
                        ignoredCount += 1
                        return
                    }
                    if excludeScreenshots && asset.mediaSubtypes.contains(.photoScreenshot) {
                        return
                    }

                    // Up-to-date mapping → skip cheaply without any PHAssetResource IPC (common case).
                    if !forceFullSync, let snapshot, let known = snapshot.lastKnownModificationDate, modified <= known {
                        skippedByMappingCount += 1
                        return
                    }

                    // PHAssetResource.assetResources() triggers disk/IPC — only call it
                    // for actual candidates.
                    let resources = PHAssetResource.assetResources(for: asset)
                    guard let resource = ApplePhotosSyncManager.preferredResourceStatic(in: resources, mediaType: asset.mediaType) else { return }
                    let fileSize = ApplePhotosSyncManager.resourceFileSize(resource)

                    switch ApplePhotosReuploadDecision.decide(
                        hasMapping: snapshot != nil,
                        lastKnownModificationDate: snapshot?.lastKnownModificationDate,
                        assetModificationDate: modified,
                        hasEditedResource: ApplePhotosSyncManager.hasEditedResource(in: resources),
                        lastUploadedFileSize: snapshot?.lastUploadedFileSize,
                        currentFileSize: fileSize
                    ) {
                    case .skip:
                        skippedByMappingCount += 1
                    case .reseed:
                        skippedByMappingCount += 1
                        reseeds.append(ReseedInfo(
                            localIdentifier: asset.localIdentifier,
                            modificationDate: modified,
                            fileSize: fileSize
                        ))
                    case .upload:
                        candidates.append(ApplePhotoCandidate(
                            asset: asset,
                            localIdentifier: asset.localIdentifier,
                            originalFilename: resource.originalFilename,
                            modificationDate: asset.modificationDate,
                            creationDate: asset.creationDate,
                            isRetry: false,
                            lastError: nil,
                            hasMapping: snapshot != nil,
                            resourceFileSize: fileSize
                        ))
                    }
                }

                AppLogger.upload.info("AppleSync: \(candidates.count) candidates from \(results.count) assets in window, \(skippedByMappingCount) skipped by mapping, \(ignoredCount) ignored, \(reseeds.count) reseeds (forceFullSync=\(forceFullSync))")
                continuation.resume(returning: CandidateLoadResult(
                    candidates: candidates,
                    totalWindowAssets: results.count,
                    skippedByMappingCount: skippedByMappingCount,
                    ignoredCount: ignoredCount,
                    reseeds: reseeds
                ))
            }
        }

        applyReseeds(candidateAssets.reseeds, mappings: mappingByIdentifier)
        return (candidateAssets, mappingByIdentifier)
    }

    private func loadCandidates(localIdentifiers: Set<String>) async -> (CandidateLoadResult, [String: ApplePhotosAssetMapping]) {
        let mappings = (try? modelContext.fetch(FetchDescriptor<ApplePhotosAssetMapping>())) ?? []
        let mappingByIdentifier = Dictionary(uniqueKeysWithValues: mappings.map { ($0.localIdentifier, $0) })
        // Auch der explizit ausgewählte Pfad respektiert die Ignorier-Liste: sonst
        // würde ein Asset, das im selben Lauf ignoriert wurde, trotzdem hochgeladen.
        let ignoredIdentifiers = loadIgnoredIdentifiers()
        let requestedIds = localIdentifiers.subtracting(ignoredIdentifiers)
        let ids = Array(requestedIds)
        guard !ids.isEmpty else {
            return (
                CandidateLoadResult(
                    candidates: [],
                    totalWindowAssets: 0,
                    skippedByMappingCount: 0,
                    ignoredCount: localIdentifiers.count,
                    reseeds: []
                ),
                mappingByIdentifier
            )
        }

        let mappedIds = Set(mappingByIdentifier.keys)
        let candidates: [ApplePhotoCandidate] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                var candidates: [ApplePhotoCandidate] = []
                assets.enumerateObjects { asset, _, _ in
                    let resources = PHAssetResource.assetResources(for: asset)
                    guard let resource = ApplePhotosSyncManager.preferredResourceStatic(in: resources, mediaType: asset.mediaType) else { return }
                    candidates.append(
                        ApplePhotoCandidate(
                            asset: asset,
                            localIdentifier: asset.localIdentifier,
                            originalFilename: resource.originalFilename,
                            modificationDate: asset.modificationDate,
                            creationDate: asset.creationDate,
                            isRetry: false,
                            lastError: nil,
                            hasMapping: mappedIds.contains(asset.localIdentifier),
                            resourceFileSize: ApplePhotosSyncManager.resourceFileSize(resource)
                        )
                    )
                }
                continuation.resume(returning: candidates)
            }
        }

        return (
            CandidateLoadResult(
                candidates: candidates,
                totalWindowAssets: requestedIds.count,
                skippedByMappingCount: 0,
                ignoredCount: localIdentifiers.count - requestedIds.count,
                reseeds: []
            ),
            mappingByIdentifier
        )
    }

    /// True wenn das Asset Edit-Artefakte hat. Reine Metadaten-Änderungen
    /// (Favorit, Album, Bildanalyse) erzeugen keine dieser Ressourcen.
    nonisolated fileprivate static func hasEditedResource(in resources: [PHAssetResource]) -> Bool {
        resources.contains {
            $0.type == .adjustmentData
                || $0.type == .fullSizePhoto
                || $0.type == .alternatePhoto
                || $0.type == .fullSizeVideo
        }
    }

    /// Dateigröße einer PHAssetResource. Läuft über KVC ("fileSize" ist kein
    /// dokumentiertes API), daher optional — bei Fehlschlag entscheidet die
    /// Heuristik konservativ (Upload statt Verlust eines echten Edits).
    nonisolated fileprivate static func resourceFileSize(_ resource: PHAssetResource) -> Int64? {
        (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    /// Static helper so it can be called from the nonisolated background queue closure above.
    /// Vorgabewert entfernt: `.unknown` nahm den Foto-Zweig, ein weggelassener
    /// Parameter hätte für ein Video also stillschweigend ein Standbild geliefert.
    /// Alle Aufrufer geben den Typ ohnehin an.
    nonisolated private static func preferredResourceStatic(in resources: [PHAssetResource], mediaType: PHAssetMediaType) -> PHAssetResource? {
        AppleResourcePicker.preferred(resources, mediaType: mediaType)
    }

    private func upsertMapping(
        localIdentifier: String,
        immichAssetId: String,
        modificationDate: Date?,
        fileSize: Int64?,
        existingMappings: [String: ApplePhotosAssetMapping],
        saveImmediately: Bool = true
    ) {
        if let existing = existingMappings[localIdentifier] {
            existing.immichAssetId = immichAssetId
            existing.lastKnownModificationDate = modificationDate
            existing.uploadedAt = Date()
            existing.lastUploadedFileSize = fileSize ?? existing.lastUploadedFileSize
        } else {
            modelContext.insert(
                ApplePhotosAssetMapping(
                    localIdentifier: localIdentifier,
                    immichAssetId: immichAssetId,
                    lastKnownModificationDate: modificationDate,
                    lastUploadedFileSize: fileSize
                )
            )
        }
        if saveImmediately {
            saveState()
        }
    }

    func loadFailureCandidates(now: Date, onlyDue: Bool, deleteMissing: Bool) -> [ApplePhotoCandidate] {
        let failures = (try? modelContext.fetch(FetchDescriptor<ApplePhotosSyncFailure>())) ?? []
        // Retries umgehen bewusst den "bereits vorhanden"-Filter — ohne diese
        // Bereinigung käme ein ignoriertes Asset über die Failure-Zeile zurück.
        let ignoredIdentifiers = loadIgnoredIdentifiers()
        let (ignoredFailures, activeFailures) = failures.reduce(
            into: ([ApplePhotosSyncFailure](), [ApplePhotosSyncFailure]())
        ) { partial, failure in
            if ignoredIdentifiers.contains(failure.localIdentifier) {
                partial.0.append(failure)
            } else {
                partial.1.append(failure)
            }
        }
        if !ignoredFailures.isEmpty {
            for failure in ignoredFailures {
                modelContext.delete(failure)
            }
            AppLogger.upload.info("AppleSync: \(ignoredFailures.count) Retry-Eintrag/-Einträge für ignorierte Assets entfernt")
            saveState()
        }

        let dueFailures = activeFailures.filter { failure in
            guard onlyDue else { return true }
            guard let nextRetryAt = failure.nextRetryAt else { return true }
            return nextRetryAt <= now
        }
        guard !dueFailures.isEmpty else { return [] }

        let ids = dueFailures.map(\.localIdentifier)
        let failuresById = Dictionary(uniqueKeysWithValues: dueFailures.map { ($0.localIdentifier, $0) })
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var candidates: [ApplePhotoCandidate] = []
        var foundIds = Set<String>()

        assets.enumerateObjects { asset, _, _ in
            let localIdentifier = asset.localIdentifier
            guard let failure = failuresById[localIdentifier] else { return }
            foundIds.insert(localIdentifier)
            let resources = PHAssetResource.assetResources(for: asset)
            let filename = ApplePhotosSyncManager
                .preferredResourceStatic(in: resources, mediaType: asset.mediaType)?
                .originalFilename ?? failure.originalFilename
            candidates.append(
                ApplePhotoCandidate(
                    asset: asset,
                    localIdentifier: localIdentifier,
                    originalFilename: filename,
                    modificationDate: asset.modificationDate ?? failure.modificationDate,
                    creationDate: asset.creationDate ?? failure.creationDate,
                    isRetry: true,
                    lastError: failure.lastError,
                    hasMapping: false,
                    resourceFileSize: ApplePhotosSyncManager
                        .preferredResourceStatic(in: resources, mediaType: asset.mediaType)
                        .flatMap { ApplePhotosSyncManager.resourceFileSize($0) }
                )
            )
        }

        if deleteMissing {
            for failure in dueFailures where !foundIds.contains(failure.localIdentifier) {
                AppLogger.upload.info("AppleSync: dropping retry entry for missing Photos asset \(failure.originalFilename)")
                modelContext.delete(failure)
            }
            saveState()
        }
        return candidates
    }

    private func recordFailure(candidate: ApplePhotoCandidate, errorMessage: String) {
        let id = candidate.localIdentifier
        let descriptor = FetchDescriptor<ApplePhotosSyncFailure>(
            predicate: #Predicate { $0.localIdentifier == id }
        )
        let now = Date()
        let nextRetryAt = now.addingTimeInterval(perAssetRetryDelays.last ?? 120)
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.originalFilename = candidate.originalFilename
            existing.creationDate = candidate.creationDate
            existing.modificationDate = candidate.modificationDate
            existing.lastError = errorMessage
            existing.attemptCount += 1
            existing.lastAttemptAt = now
            existing.nextRetryAt = nextRetryAt
        } else {
            modelContext.insert(
                ApplePhotosSyncFailure(
                    localIdentifier: candidate.localIdentifier,
                    originalFilename: candidate.originalFilename,
                    creationDate: candidate.creationDate,
                    modificationDate: candidate.modificationDate,
                    lastError: errorMessage,
                    attemptCount: 1,
                    lastAttemptAt: now,
                    nextRetryAt: nextRetryAt
                )
            )
        }
        saveState()
    }

    func removeFailure(localIdentifier: String) {
        let id = localIdentifier
        let descriptor = FetchDescriptor<ApplePhotosSyncFailure>(
            predicate: #Predicate { $0.localIdentifier == id }
        )
        if let failure = try? modelContext.fetch(descriptor).first {
            modelContext.delete(failure)
            saveState()
        }
    }

    private func refreshPendingFailureCount(_ state: ApplePhotosSyncState) {
        state.pendingFailureCount = (try? modelContext.fetchCount(FetchDescriptor<ApplePhotosSyncFailure>())) ?? 0
    }

    private func uploadApplePhoto(url: URL, localIdentifier: String, livePhotoVideoId: String? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            uploadManager.enqueueApplePhoto(url: url, localIdentifier: localIdentifier, livePhotoVideoId: livePhotoVideoId) { result in
                continuation.resume(with: result)
            }
        }
    }

    private func export(asset: PHAsset, into directory: URL) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = preferredResource(in: resources, mediaType: asset.mediaType) else {
            throw ApplePhotosSyncError.exportFailed("No exportable asset resource found.")
        }

        let safeId = asset.localIdentifier.replacingOccurrences(of: "/", with: "_")
        let fileName = "\(safeId)-\(resource.originalFilename)"
        let outputURL = directory.appending(path: fileName)

        let requestOptions = PHAssetResourceRequestOptions()
        requestOptions.isNetworkAccessAllowed = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(
                for: resource,
                toFile: outputURL,
                options: requestOptions
            ) { error in
                if let error {
                    continuation.resume(throwing: ApplePhotosSyncError.exportFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        // Filesystem-Timestamps auf Originaldatum setzen —
        // verhindert dass der Upload-Fallback das heutige Exportdatum verwendet
        if let creationDate = asset.creationDate {
            try? FileManager.default.setAttributes(
                [
                    FileAttributeKey.creationDate: creationDate,
                    FileAttributeKey.modificationDate: asset.modificationDate ?? creationDate
                ],
                ofItemAtPath: outputURL.path
            )
        }

        return outputURL
    }

    /// Export a specific PHAssetResource (used for Live Photo paired video).
    private func exportResource(_ resource: PHAssetResource, asset: PHAsset, into directory: URL) async throws -> URL {
        let safeId = asset.localIdentifier.replacingOccurrences(of: "/", with: "_")
        let fileName = "\(safeId)-\(resource.originalFilename)"
        let outputURL = directory.appending(path: fileName)

        let requestOptions = PHAssetResourceRequestOptions()
        requestOptions.isNetworkAccessAllowed = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(
                for: resource,
                toFile: outputURL,
                options: requestOptions
            ) { error in
                if let error {
                    continuation.resume(throwing: ApplePhotosSyncError.exportFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        if let creationDate = asset.creationDate {
            try? FileManager.default.setAttributes(
                [.creationDate: creationDate, .modificationDate: asset.modificationDate ?? creationDate],
                ofItemAtPath: outputURL.path
            )
        }

        return outputURL
    }

    /// Returns the paired video resource for a Live Photo asset, if present.
    ///
    /// Die Auswahlregel liegt in `AppleResourcePicker` — dieselbe, die die
    /// Löschprüfung benutzt. Zwei eigene Reihenfolgen bedeuteten: hochgeladen wird
    /// die eine Fassung, geprüft die andere.
    private func livePhotoPairedVideoResource(for asset: PHAsset) -> PHAssetResource? {
        guard asset.mediaSubtypes.contains(.photoLive) else { return nil }
        return AppleResourcePicker.pairedVideo(PHAssetResource.assetResources(for: asset))
    }

    /// Stapelt RAW-Hälfte und/oder die alte Fassung unter ein frisch
    /// hochgeladenes Asset (`ApplePhotosNeuStapel`).
    ///
    /// Scheitert der volle Stapel — etwa weil die alte Fassung inzwischen im
    /// Papierkorb liegt —, wird wenigstens das RAW wie früher gestapelt; sonst
    /// verlöre ein bearbeitetes RAW+HEIC-Foto seine Paarung.
    private func stapleNachUpload(
        assetId: String,
        previousMainAssetId: String?,
        rawAssetId: String?,
        candidate: ApplePhotoCandidate,
        mappings: [String: ApplePhotosAssetMapping]
    ) async {
        var alterStapel: [String]?
        if let previousMainAssetId, previousMainAssetId != assetId,
           let (existingStackId, existingMembers) = await fetchStackInfo(for: previousMainAssetId) {
            // Immich nimmt ein Kind eines fremden Stapels nicht mit; der alte
            // Stapel wird deshalb aufgelöst und seine Mitglieder kommen mit.
            do {
                try await apiClient.deleteStack(stackId: existingStackId)
                GridIndexStore.shared.removeStack(stackId: existingStackId)
                alterStapel = existingMembers
                AppLogger.upload.info("AppleSync: dissolved existing stack \(existingStackId) to re-stack with edited version \(assetId)")
            } catch {
                AppLogger.upload.warning("AppleSync: failed to delete previous stack \(existingStackId): \(error.localizedDescription)")
                alterStapel = existingMembers
            }
        }

        let childAssetIds = ApplePhotosNeuStapel.kinder(
            neu: assetId,
            vorher: previousMainAssetId,
            alterStapel: alterStapel,
            raw: rawAssetId
        )
        guard !childAssetIds.isEmpty else { return }

        let rawIds = Set([rawAssetId, mappings[candidate.localIdentifier + "/raw"]?.immichAssetId].compactMap { $0 })
        var versuche = [childAssetIds]
        if let rawAssetId, rawAssetId != assetId, childAssetIds != [rawAssetId] {
            versuche.append([rawAssetId])
        }
        for kinder in versuche {
            do {
                let stackId = try await apiClient.createStack(primaryAssetId: assetId, childAssetIds: kinder)
                AppLogger.upload.info("AppleSync: stacked \(kinder.count) child asset(s) under primary (\(assetId)), stackId: \(stackId)")
                let badge = ApplePhotosNeuStapel.badge(kinder: kinder, rawIds: rawIds, dateiname: candidate.originalFilename)
                GridIndexStore.shared.updateStack(primaryId: assetId, childIds: kinder, stackId: stackId, badgeText: badge)
                NotificationCenter.default.post(
                    name: .assetsDidChange,
                    object: nil,
                    userInfo: ["ids": [assetId] + kinder]
                )
                NotificationCenter.default.post(name: .localAssetMutation, object: nil)
                return
            } catch {
                AppLogger.upload.warning("AppleSync: failed to create stack for primary \(assetId) and children \(kinder): \(error.localizedDescription)")
            }
        }
    }

    /// Liefert stackId und Mitglieds-IDs für ein Asset, falls es bereits Teil eines Stacks ist.
    private func fetchStackInfo(for assetId: String) async -> (stackId: String, memberIds: [String])? {
        if let localStackId = GridIndexStore.shared.stackId(forAssetId: assetId) {
            let members = GridIndexStore.shared.loadStackAssets(stackId: localStackId).map(\.id)
            if !members.isEmpty {
                return (localStackId, members)
            }
        }
        // Fallback: Server API prüfen, falls der lokale Cache den Stack noch nicht kennt
        if let detail = try? await apiClient.getAssetDetail(id: assetId), let serverStackId = detail.stackId {
            if let allStacks = try? await apiClient.getStacks(),
               let found = allStacks.first(where: { $0.id == serverStackId || $0.assets.contains(where: { $0.id == assetId }) }) {
                return (found.id, found.assets.map(\.id))
            }
        }
        return nil
    }

    /// Returns the paired RAW resource for a RAW+HEIC/JPEG photo, if present.
    private func pairedRawResource(for asset: PHAsset) -> PHAssetResource? {
        guard asset.mediaType == .image else { return nil }
        return AppleResourcePicker.pairedRaw(PHAssetResource.assetResources(for: asset))
    }

    private func preferredResource(in resources: [PHAssetResource], mediaType: PHAssetMediaType = .unknown) -> PHAssetResource? {
        ApplePhotosSyncManager.preferredResourceStatic(in: resources, mediaType: mediaType)
    }

    func fetchOrCreateState() -> ApplePhotosSyncState {
        if let existing = try? modelContext.fetch(FetchDescriptor<ApplePhotosSyncState>()).first {
            return existing
        }
        let state = ApplePhotosSyncState()
        modelContext.insert(state)
        saveState()
        return state
    }

    func saveState() {
        try? modelContext.save()
    }

    private func notifyProgress(_ state: ApplePhotosSyncState) {
        NotificationCenter.default.post(
            name: .applePhotosSyncProgressChanged,
            object: nil,
            userInfo: [
                "isRunning": state.isRunning,
                "windowAssetCount": state.lastRunWindowAssetCount,
                "scannedCount": state.lastRunScannedCount,
                "skippedByMappingCount": state.lastRunSkippedByMappingCount,
                "alreadyPresentCount": state.lastRunAlreadyPresentCount,
                "enqueuedCount": state.lastRunEnqueuedCount,
                "retriedCount": state.lastRunRetriedCount,
                "failedCount": state.lastRunFailedCount,
                "pendingFailureCount": state.pendingFailureCount
            ]
        )
    }

    func recoverStaleRunningStateIfNeeded() {
        let descriptor = FetchDescriptor<ApplePhotosSyncState>()
        guard let state = try? modelContext.fetch(descriptor).first, state.isRunning else { return }
        state.isRunning = false
        if state.lastError == nil || state.lastError?.isEmpty == true {
            state.lastError = "Der letzte Lauf wurde unterbrochen."
        }
        refreshPendingFailureCount(state)
        saveState()
        notifyProgress(state)
    }

    func ensurePhotoAuthorization() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let newStatus: PHAuthorizationStatus = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { authStatus in
                    continuation.resume(returning: authStatus)
                }
            }
            return newStatus == .authorized || newStatus == .limited
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}
