import Foundation
import SwiftData

// MARK: - Upload Session

/// Groups related uploads (e.g. one drag-drop batch or one album sync) for UI and retry.
struct UploadSession: Identifiable {
    let id: UUID
    let label: String
    let createdAt: Date

    init(id: UUID = UUID(), label: String, createdAt: Date = Date()) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
    }
}

// MARK: - Upload Item

/// Tracks the state of a single upload
struct UploadItem: Identifiable {
    let id: UUID
    let fileURL: URL
    let fileName: String
    let albumId: String?           // nil = upload to library only
    let sourceLocalIdentifier: String?
    let livePhotoVideoId: String?  // Immich asset ID of the paired video (for Live Photos)
    let sessionId: UUID
    /// Whether this item was persisted to SwiftData (file-based uploads only; not Apple Photos temp-exports)
    let isPersisted: Bool
    var state: UploadState = .pending
    var progress: Double = 0
    var retryCount: Int = 0

    init(
        id: UUID = UUID(),
        fileURL: URL,
        fileName: String,
        albumId: String?,
        sourceLocalIdentifier: String?,
        livePhotoVideoId: String? = nil,
        sessionId: UUID = UUID(),
        isPersisted: Bool = false,
        retryCount: Int = 0
    ) {
        self.id = id
        self.fileURL = fileURL
        self.fileName = fileName
        self.albumId = albumId
        self.sourceLocalIdentifier = sourceLocalIdentifier
        self.livePhotoVideoId = livePhotoVideoId
        self.sessionId = sessionId
        self.isPersisted = isPersisted
        self.retryCount = retryCount
    }

    enum UploadState: Equatable {
        case pending
        case uploading
        case complete(assetId: String)
        case duplicate(assetId: String)
        case failed(String)
        case retrying(attempt: Int, after: TimeInterval)
        /// Upload succeeded but the server checksum does not match the local SHA-1.
        case checksumMismatch(assetId: String, localHash: String, serverHash: String)
    }
}

// MARK: - Retry Policy

enum RetryPolicy {
    static let maxAttempts = 3
    /// Backoff delays in seconds: 5s, 30s, 5min
    static let backoffDelays: [TimeInterval] = [5, 30, 300]

    static func delay(for attempt: Int) -> TimeInterval {
        backoffDelays[min(attempt, backoffDelays.count - 1)]
    }

    /// Returns true for transient errors (network, server overload) that are worth retrying.
    static func isRetryable(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost,
                 .timedOut, .cannotConnectToHost, .cannotFindHost,
                 .dnsLookupFailed, .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        if case APIError.httpError(let code) = error, (500...599).contains(code) {
            return true
        }
        return false
    }
}

/// Manages concurrent file uploads to Immich.
@Observable
@MainActor
final class UploadManager {
    var items: [UploadItem] = []
    var sessions: [UploadSession] = []

    var isUploading: Bool {
        items.contains(where: {
            $0.state == .uploading || $0.state == .pending
            || { if case .retrying = $0.state { return true }; return false }($0)
        })
    }

    var completedCount: Int {
        items.filter {
            if case .complete = $0.state { return true }
            if case .duplicate = $0.state { return true }
            if case .checksumMismatch = $0.state { return true }
            return false
        }.count
    }
    var duplicateCount: Int { items.filter { if case .duplicate = $0.state { return true }; return false }.count }
    var failedCount: Int { items.filter { if case .failed = $0.state { return true }; return false }.count }
    var checksumMismatchCount: Int { items.filter { if case .checksumMismatch = $0.state { return true }; return false }.count }

    /// Fraction of uploads that should trigger a stichproben-style checksum validation.
    /// 10 % of completed (non-duplicate) uploads are spot-checked.
    nonisolated private static let checksumSampleRate: Double = 0.10

    let apiClient: ImmichAPIClient
    private let defaults: UserDefaults
    /// Bei jedem Aufruf frisch gelesen: Ein geänderter Regler greift schon im laufenden
    /// Upload, ohne Neustart.
    var maxConcurrent: Int { UploadParallelitaet.wert(defaults: defaults) }
    var completionHandlers: [UUID: (Result<String, Error>) -> Void] = [:]
    /// Laufende `upload`-Tasks je Item — nur so lässt sich ein Apple-Fotos-Lauf mitten
    /// in einer Übertragung abbrechen (`cancelApplePhotoUploads`).
    var uploadTasks: [UUID: Task<Void, Never>] = [:]

    // SwiftData context for persistent queue (optional – set after init by the owning view)
    var modelContext: ModelContext?

    /// Anteil der Uploads, der stichprobenartig per Checksumme geprüft wird.
    /// Injizierbar für Tests (1.0 = jeder Upload wird geprüft).
    let checksumSampleRate: Double

    /// Eigene URLSession auf Basis von `apiClient.sessionConfiguration` (mit `SichereWeiterleitung.shared`).
    let uploadSession: URLSession
    /// Injizierbare Retry-Verzögerung (für schnelle Tests ohne 5–15 s Wartezeit).
    private let retryDelayProvider: @Sendable (Int) -> TimeInterval

    init(
        apiClient: ImmichAPIClient,
        checksumSampleRate: Double = UploadManager.checksumSampleRate,
        defaults: UserDefaults = AppEnvironment.defaults,
        retryDelayProvider: @escaping @Sendable (Int) -> TimeInterval = { RetryPolicy.delay(for: $0) }
    ) {
        self.apiClient = apiClient
        self.checksumSampleRate = checksumSampleRate
        self.defaults = defaults
        self.retryDelayProvider = retryDelayProvider
        let uploadConfig = (apiClient.sessionConfiguration.copy() as? URLSessionConfiguration) ?? .default
        self.uploadSession = URLSession.mitSichererWeiterleitung(uploadConfig)
    }

    isolated deinit {
        for task in uploadTasks.values {
            task.cancel()
        }
        uploadTasks.removeAll()
        uploadSession.finishTasksAndInvalidate()
    }

    // MARK: - Queue Processing

    func processQueue() {
        let activeCount = items.filter { $0.state == .uploading }.count
        let remaining = maxConcurrent - activeCount

        guard remaining > 0 else { return }

        // Der Zustandswechsel gehört **hierhin** und nicht in `upload`: `Task { }`
        // startet erst nach dem laufenden Durchlauf. Setzte erst `upload` den
        // Zustand, stünde das Item bis dahin weiter auf `.pending` — und jeder
        // weitere `processQueue`-Aufruf im selben Durchlauf reihte es erneut ein.
        //
        // Das ist keine graue Theorie: `MainView` und `AlbumDetailView` reihen beim
        // Ziehen **je Datei** einzeln ein, alle im selben Durchlauf. Sechs gezogene
        // Dateien ergaben so 27 gleichzeitige Uploads statt sechs, `maxConcurrent`
        // war wirkungslos, und der Vorab-Abgleich per Prüfsumme konnte nicht
        // greifen, weil alle Läufe gleichzeitig starteten — der Server kannte die
        // Datei noch nicht. Bei großen Videos ging das direkt in die Leitung.
        let claimed = items.indices.filter { items[$0].state == .pending }.prefix(remaining)
        for index in claimed {
            items[index].state = .uploading
        }

        for item in claimed.map({ items[$0] }) {
            uploadTasks[item.id] = Task { [weak self] in
                await self?.upload(item)
            }
        }
    }

    /// Bricht alle Apple-Fotos-Übertragungen ab: laufende per Task-Abbruch (URLSession
    /// wirft dann `.cancelled`), noch wartende fallen aus der Warteschlange. Beide
    /// melden sich mit `CancellationError` zurück, ohne als Fehlschlag zu zählen.
    func cancelApplePhotoUploads() {
        var toRemoveIds: Set<UUID> = []
        for item in items where item.sourceLocalIdentifier != nil && !Self.isFinished(item) {
            if let task = uploadTasks.removeValue(forKey: item.id) {
                task.cancel()
                if case .retrying = item.state {
                    toRemoveIds.insert(item.id)
                    completionHandlers.removeValue(forKey: item.id)?(.failure(CancellationError()))
                }
            } else {
                toRemoveIds.insert(item.id)
                completionHandlers.removeValue(forKey: item.id)?(.failure(CancellationError()))
            }
        }
        if !toRemoveIds.isEmpty {
            items.removeAll { toRemoveIds.contains($0.id) }
        }
    }

    private func upload(_ item: UploadItem) async {
        var scheduledRetry = false
        defer {
            if !scheduledRetry {
                uploadTasks.removeValue(forKey: item.id)
            }
        }
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        // `processQueue` hat das Item bereits belegt; die Zuweisung hält `upload`
        // für sich genommen vollständig und ist ein reiner Selbstläufer.
        items[index].state = .uploading

        do {
            // 1. Hash the file — ausdrücklich vom Hauptthread herunter.
            //
            // `computeSHA1` ist synchron und streamt die ganze Datei. `nonisolated`
            // hebt nur die Isolationspflicht auf, es wechselt nicht den Thread: Aus
            // diesem `@MainActor`-Kontext heraus lief der Lesevorgang bisher auf dem
            // Hauptthread, und bei einem mehrere Gigabyte großen Video stand die
            // Oberfläche so lange. `.utility` statt `.background`, weil letzteres
            // neben einem laufenden Sync verhungert.
            let fileURL = item.fileURL
            guard let hash = await Task.detached(priority: .utility, operation: {
                Self.computeSHA1(url: fileURL)
            }).value else {
                throw NSError(domain: "UploadError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to compute file hash"])
            }

            // 2. Preflight duplicate check
            let checkItem = AssetBulkUploadCheckItem(id: item.fileName, checksum: hash)
            let checkResults = try await apiClient.checkBulkUpload(assets: [checkItem])

            let assetId: String
            let isDuplicate: Bool

            if let result = checkResults.first, result.action == "reject", let existingId = result.assetId {
                // Server already has this image! Skip actual upload.
                AppLogger.upload.info("File \(item.fileName) is a duplicate (assetId: \(existingId)), skipping upload.")
                assetId = existingId
                isDuplicate = true
            } else {
                // Not a duplicate (or server didn't provide assetId), proceed to upload
                let uploadResult = try await performUpload(item)
                assetId = uploadResult.id
                isDuplicate = uploadResult.isDuplicate
            }

            // MARK: Checksum spot-check (stichprobenartig, ~10 % der Uploads)
            var finalState: UploadItem.UploadState
            if isDuplicate {
                finalState = .duplicate(assetId: assetId)
            } else if shouldValidateChecksum(), let serverAssetChecksum = try? await fetchServerChecksum(assetId: assetId) {
                // Compare server SHA-1 against the local hash computed during preflight.
                // Wiederverwendet statt neu gerechnet: Es ist dieselbe Datei und
                // derselbe Wert, und ein zweiter Durchlauf läse sie noch einmal
                // vollständig — bei jedem zehnten Upload, für nichts.
                let localHash = hash
                // Immich returns checksum as base64 — convert to hex for comparison
                let serverHex = base64ToHex(serverAssetChecksum)
                if !localHash.isEmpty && !serverHex.isEmpty && localHash != serverHex {
                    AppLogger.upload.error("Checksum mismatch for \(item.fileName): local=\(localHash) server=\(serverHex) — retrying upload")

                    // Delete the corrupted asset on the server, then re-upload once.
                    try? await apiClient.deleteAssets(ids: [assetId], force: true)
                    let retryResult = try await performUpload(item)
                    let retryId = retryResult.id

                    // Validate retry checksum
                    if let retryServerChecksum = try? await fetchServerChecksum(assetId: retryId) {
                        let retryServerHex = base64ToHex(retryServerChecksum)
                        if !localHash.isEmpty && !retryServerHex.isEmpty && localHash != retryServerHex {
                            AppLogger.upload.error("Checksum mismatch persists after retry for \(item.fileName): local=\(localHash) server=\(retryServerHex)")
                            finalState = .checksumMismatch(assetId: retryId, localHash: localHash, serverHash: retryServerHex)
                        } else {
                            AppLogger.upload.info("Checksum OK after retry for \(item.fileName): \(localHash)")
                            finalState = .complete(assetId: retryId)
                        }
                    } else {
                        // Could not re-verify — treat as success to avoid false positives
                        finalState = .complete(assetId: retryId)
                    }
                } else {
                    AppLogger.upload.debug("Checksum OK for \(item.fileName): \(localHash)")
                    finalState = .complete(assetId: assetId)
                }
            } else {
                finalState = .complete(assetId: assetId)
            }

            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx].state = finalState
            }
            removePersistedItem(id: item.id)
            // Die endgültige Asset-ID kann von `assetId` abweichen: bei einem
            // Checksummen-Fehler wird das hochgeladene Asset gelöscht und neu
            // hochgeladen — `assetId` zeigt danach auf ein gelöschtes Asset.
            // Alles Nachgelagerte muss deshalb `finalAssetId` verwenden.
            // For persistent checksumMismatch the caller is notified with success so the grid
            // still shows the asset; the mismatch is surfaced via the warning banner / log.
            let finalAssetId: String
            if case .checksumMismatch(let aid, _, _) = finalState { finalAssetId = aid }
            else if case .complete(let aid) = finalState { finalAssetId = aid }
            else { finalAssetId = assetId }
            completionHandlers.removeValue(forKey: item.id)?(.success(finalAssetId))

            // If album specified, add asset to album
            //
            // Der Fehlschlag wird vermerkt statt verschluckt. Der Upload selbst ist
            // geglückt — das Foto liegt in der Bibliothek —, aber die Zuordnung ist
            // genau das, was der Nutzer wollte: Dieser Pfad läuft beim Ziehen in ein
            // Album (`AlbumDetailView`) und beim Import mit gewähltem Album. Ohne
            // Vermerk meldete der Lauf „vollständig hochgeladen", und niemand erführe,
            // dass das Album leer blieb.
            //
            // Der Zustand des Items bleibt `.complete`: Das Hochladen *ist* gelungen,
            // und eine Meldung als Fehlschlag ließe das Foto aus dem Raster
            // verschwinden. Sichtbar wird es über den Sitzungs-Log — derselbe Weg, den
            // der Kommentar oben für die Prüfsummen-Abweichung beschreibt.
            if let albumId = item.albumId {
                do {
                    try await apiClient.addAssetsToAlbum(albumId: albumId, assetIds: [finalAssetId])
                } catch {
                    albumAssignmentFailures[item.id] = "Album-Zuordnung fehlgeschlagen: \(error.localizedDescription)"
                    AppLogger.upload.error(
                        "Album-Zuordnung für \(finalAssetId) → \(albumId) fehlgeschlagen: \(error)"
                    )
                }
            }

            // Fetch fresh asset from server so the grid can show it immediately
            // For videos, Immich may still be processing — getAssetDetail could fail
            var uploadedAsset: Asset
            if let serverAsset = try? await apiClient.getAssetDetail(id: finalAssetId) {
                AppLogger.upload.info("Fetched asset detail for \(assetId): type=\(String(describing: serverAsset.type))")
                uploadedAsset = serverAsset
            } else {
                // Build a minimal asset from upload metadata so it still appears in the grid
                AppLogger.upload.warning("getAssetDetail failed for \(assetId), building from upload metadata")
                let createdAt = await EXIFExtractor.extractCreationDate(from: item.fileURL) ??
                    (try? FileManager.default.attributesOfItem(atPath: item.fileURL.path))?[.creationDate] as? Date ?? Date()

                // Millisekunden sind Pflicht: Asset.createdDate (und die
                // gleichnamige Property auf CachedAsset) parsen nur mit
                // .withFractionalSeconds — ohne sie bleibt das Datum des
                // Assets im Grid unlesbar.
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let videoExtensions: Set<String> = ["mp4", "mov", "avi", "mkv", "webm", "m4v", "mxf"]
                let isVideo = videoExtensions.contains(item.fileURL.pathExtension.lowercased())

                uploadedAsset = Asset(
                    id: finalAssetId,
                    type: isVideo ? .video : .image,
                    originalFileName: item.fileName,
                    fileCreatedAt: formatter.string(from: createdAt),
                    fileModifiedAt: formatter.string(from: createdAt),
                    isFavorite: false
                )
            }

            NotificationCenter.default.post(
                name: .assetsDidChange,
                object: nil,
                userInfo: ["uploadedAsset": uploadedAsset]
            )
            NotificationCenter.default.post(name: .localAssetMutation, object: nil)

            // If the first getAssetDetail fetch returned nil or an asset without a
            // thumbhash (server was still processing), schedule a retry after 4 seconds
            // so the thumbnail appears without waiting for the next background sync.
            if uploadedAsset.thumbhash == nil {
                let retryId = finalAssetId
                let client = apiClient
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    guard let refreshed = try? await client.getAssetDetail(id: retryId),
                          refreshed.thumbhash != nil else { return }
                    NotificationCenter.default.post(
                        name: .assetsDidChange,
                        object: nil,
                        userInfo: ["uploadedAsset": refreshed]
                    )
                }
            }
        } catch where Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            // Vom Nutzer abgebrochen (Apple-Fotos-Lauf): kein Fehlschlag, kein Wiederholen.
            AppLogger.upload.info("Upload '\(item.fileName)' abgebrochen")
            items.removeAll { $0.id == item.id }
            completionHandlers.removeValue(forKey: item.id)?(.failure(CancellationError()))
        } catch {
            let currentRetry = items.first(where: { $0.id == item.id })?.retryCount ?? 0
            let canRetry = item.isPersisted
                && RetryPolicy.isRetryable(error)
                && currentRetry < RetryPolicy.maxAttempts

            if canRetry {
                let delay = retryDelayProvider(currentRetry)
                let attempt = currentRetry + 1
                AppLogger.upload.warning("Upload '\(item.fileName)' failed (attempt \(attempt)/\(RetryPolicy.maxAttempts)): \(error.localizedDescription) — retrying in \(Int(delay))s")

                if let idx = items.firstIndex(where: { $0.id == item.id }) {
                    items[idx].retryCount = attempt
                    items[idx].state = .retrying(attempt: attempt, after: delay)
                    updatePersistedRetryCount(for: items[idx])
                }
                let itemId = item.id
                scheduledRetry = true
                uploadTasks[itemId] = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(delay))
                    } catch {
                        self?.uploadTasks.removeValue(forKey: itemId)
                        return
                    }
                    guard let self, !Task.isCancelled else { return }
                    self.uploadTasks.removeValue(forKey: itemId)
                    if let idx = self.items.firstIndex(where: { $0.id == itemId }),
                       case .retrying = self.items[idx].state {
                        self.items[idx].state = .pending
                        self.processQueue()
                    }
                }
            } else {
                AppLogger.upload.error("Upload '\(item.fileName)' permanently failed: \(error.localizedDescription)")
                if let idx = items.firstIndex(where: { $0.id == item.id }) {
                    items[idx].state = .failed(error.localizedDescription)
                    // Keep in SwiftData so the user can inspect / retry manually
                    updatePersistedRetryCount(for: items[idx])
                }
                completionHandlers.removeValue(forKey: item.id)?(.failure(error))
            }
        }

        processQueue()
        writeSessionLogIfComplete(sessionId: item.sessionId)
    }

    /// Album-Zuordnungen, die nach geglücktem Upload fehlschlugen — je Item.
    ///
    /// Getrennt vom `state` des Items gehalten: Der Upload ist gelungen, das Item
    /// bleibt `.complete`. Nur der Sitzungs-Log nennt den Rest.
    private var albumAssignmentFailures: [UUID: String] = [:]

    /// Write a SyncLogEntry for a session once all its items have finished.
    private func writeSessionLogIfComplete(sessionId: UUID) {
        let sessionItems = items.filter { $0.sessionId == sessionId }
        // Über `isFinished`, nicht über ein eigenes `switch`: Das trug hier ein
        // `default:` und hätte einen neuen Zustand still als „nicht fertig" behandelt —
        // der Sitzungs-Log wäre dann für die ganze Sitzung nie geschrieben worden.
        let allDone = sessionItems.allSatisfy(Self.isFinished)
        guard allDone, !sessionItems.isEmpty else { return }

        let label = sessions.first(where: { $0.id == sessionId })?.label ?? "Upload"
        let uploadedCount  = sessionItems.filter { if case .complete       = $0.state { return true }; return false }.count
        let duplicateCount = sessionItems.filter { if case .duplicate      = $0.state { return true }; return false }.count
        let failedCount    = sessionItems.filter { if case .failed         = $0.state { return true }; return false }.count
        let mismatchCount  = sessionItems.filter { if case .checksumMismatch = $0.state { return true }; return false }.count

        let errorMessages = sessionItems.compactMap { item -> String? in
            if case .failed(let msg) = item.state { return "\(item.fileName): \(msg)" }
            if case .checksumMismatch(_, let l, let s) = item.state {
                return "\(item.fileName): checksum mismatch (local \(l.prefix(8))… ≠ server \(s.prefix(8))…)"
            }
            // Hochgeladen, aber nicht ins gewünschte Album übernommen.
            if let hinweis = albumAssignmentFailures[item.id] { return "\(item.fileName): \(hinweis)" }
            return nil
        }
        for item in sessionItems { albumAssignmentFailures.removeValue(forKey: item.id) }

        let entry = SyncLogEntry(
            kind: .upload,
            trigger: label,
            transport: .none,
            changedCount: uploadedCount + duplicateCount,
            uploadedCount: uploadedCount,
            duplicateCount: duplicateCount,
            failedCount: failedCount,
            checksumMismatchCount: mismatchCount,
            errorMessage: errorMessages.isEmpty ? nil : errorMessages.joined(separator: "\n")
        )
        SyncLogStore.shared.append(entry)
    }
}
