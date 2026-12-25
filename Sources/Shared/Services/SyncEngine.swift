import Foundation
import SwiftData
import os

struct CacheFreshnessPolicy: Sendable {
    let baseInterval: TimeInterval
    let backoffIntervals: [TimeInterval]
    let jitterRatio: Double
    let metadataSoftTTL: TimeInterval
    let staleWarningThreshold: TimeInterval

    static let balanced = CacheFreshnessPolicy(
        baseInterval: 30,
        backoffIntervals: [30, 60],   // max 60s — was 120s, too slow for new uploads to appear
        jitterRatio: 0.10,
        metadataSoftTTL: 120,
        staleWarningThreshold: 120
    )
}

enum SyncTrigger: String, Sendable {
    case launch
    case manual
    case reconnect
    case localMutation
    case replayCompleted
    case foreground
    case schedule
    /// Server pushed a change notification over the realtime event socket.
    case push
}

struct SyncCoordinatorState: Sendable {
    let isOnline: Bool
    let lastSyncDate: Date?
}

actor SyncCoordinator {
    typealias SyncRunner = @Sendable (_ trigger: SyncTrigger) async -> SyncRunResult
    typealias StateProvider = @Sendable () async -> SyncCoordinatorState

    private let policy: CacheFreshnessPolicy
    private let minWaitInterval: TimeInterval
    private let runSync: SyncRunner
    private let readState: StateProvider

    private var loopTask: Task<Void, Never>?
    private var consecutiveNoChangeCycles = 0
    /// Der laufende Intervall-Schlaf des Loops. Ein Out-of-Band-Event
    /// (foreground, reconnect, push, manual) bricht ihn ab, statt ihn auszusitzen.
    private var sleepTask: Task<Void, Never>?
    /// Serializes sync runs: a trigger arriving mid-run is queued and executed
    /// right after, instead of being silently dropped by SyncEngine's isSyncing guard.
    private var isExecuting = false
    private var pendingTrigger: SyncTrigger?

    init(
        policy: CacheFreshnessPolicy = .balanced,
        minWaitInterval: TimeInterval = 5,
        runSync: @escaping SyncRunner,
        readState: @escaping StateProvider
    ) {
        self.policy = policy
        self.minWaitInterval = max(0.01, minWaitInterval)
        self.runSync = runSync
        self.readState = readState
    }

    func start() {
        stop()
        loopTask = Task { await self.runLoop() }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        // Der Schlaf ist ein unstrukturierter Task — er erbt die Cancellation
        // des Loops nicht und muss explizit abgebrochen werden.
        sleepTask?.cancel()
        sleepTask = nil
    }

    func syncNow() async {
        wakeLoop()
        await execute(trigger: .manual)
    }

    func notifyLocalMutation() async {
        await execute(trigger: .localMutation)
    }

    /// The realtime event socket saw a server-side change — sync immediately.
    func notifyRemoteChange() async {
        wakeLoop()
        await execute(trigger: .push)
    }

    func notifyConnectivityChanged(isOnline: Bool) async {
        if isOnline {
            wakeLoop()
            await execute(trigger: .reconnect)
        }
    }

    func notifyAppDidBecomeActive() async {
        guard await !nachholenUeberfluessig(.foreground) else { return }
        wakeLoop()
        await execute(trigger: .foreground)
    }

    /// Der Event-Socket hat (wieder) verbunden: Ereignisse aus der Zeit ohne
    /// Verbindung sind verloren, ein Sync holt sie über den Checkpoint nach.
    func notifyEventSocketConnected() async {
        guard await !nachholenUeberfluessig(.reconnect) else { return }
        wakeLoop()
        await execute(trigger: .reconnect)
    }

    // MARK: - Nachholen

    /// Wie lange nach dem **Checkpoint** eines erfolgreichen Syncs ein Nachhol-Sync
    /// überflüssig ist. Der Checkpoint (`lastSyncTimestamp`) liegt 10 s vor dem
    /// Beginn jenes Syncs (`SyncEngine.nextCheckpoint`) — 20 s heißt also: Der
    /// letzte erfolgreiche Sync hat vor höchstens rund 10 s begonnen.
    ///
    /// Anlass (Messlauf `sync`, 19.09.2026): Beim Start liefen binnen 2 s drei
    /// Syncs mit je 0 Änderungen — Start-Sync, dann das Nachholen des Sockets beim
    /// ersten Verbinden, dann `didBecomeActive`. Beide Nachzügler holten eine
    /// Lücke nach, die es nicht gab.
    ///
    /// Gilt nur für Nachhol-Auslöser (`foreground`, Socket verbunden). Echte
    /// Server-Ereignisse (`push`), `manual`, lokale Änderungen und der Takt
    /// laufen immer. Was in den wenigen Sekunden zwischen Beginn des letzten Syncs
    /// und dem Nachhol-Anlass geschah, meldet der Socket selbst oder spätestens der
    /// nächste Takt (30–60 s).
    static let nachholFenster: TimeInterval = 20

    static func nachholenUeberfluessig(lastSyncDate: Date?, jetzt: Date) -> Bool {
        guard let lastSyncDate else { return false }
        let alter = jetzt.timeIntervalSince(lastSyncDate)
        return alter >= 0 && alter < nachholFenster
    }

    private func nachholenUeberfluessig(_ trigger: SyncTrigger) async -> Bool {
        let state = await readState()
        guard Self.nachholenUeberfluessig(lastSyncDate: state.lastSyncDate, jetzt: Date()) else {
            return false
        }
        AppLogger.sync.debug("Sync \(trigger.rawValue, privacy: .public) übersprungen: letzter Sync liegt erst Sekunden zurück")
        return true
    }

    func notifyOfflineReplayCompleted() async {
        await execute(trigger: .replayCompleted)
    }

    /// Returns true if the last sync finished more than `threshold` seconds ago (or has never run).
    func isLastSyncStale(threshold: TimeInterval) async -> Bool {
        let state = await readState()
        guard let lastSync = state.lastSyncDate else { return true }
        return Date().timeIntervalSince(lastSync) > threshold
    }

    // MARK: - Loop

    private func runLoop() async {
        while !Task.isCancelled {
            let state = await readState()
            if !state.isOnline {
                try? await Task.sleep(for: .seconds(5))
                continue
            }

            let base = nextInterval()
            let jitter = base * policy.jitterRatio
            let delta = Double.random(in: -jitter...jitter)
            let wait = max(minWaitInterval, base + delta)

            // Sleep for `wait` seconds OR until an out-of-band event wakes us early.
            let wokenEarly = await sleepUntilWakeOrTimeout(seconds: wait)

            guard !Task.isCancelled else { break }
            // Geweckt wurden wir nur von einem Trigger, der selbst schon
            // `execute(…)` aufruft (push, manual, foreground, reconnect) —
            // ein zusätzlicher `.schedule`-Lauf direkt dahinter wäre reine
            // Doppelarbeit. Stattdessen beginnt das Intervall neu.
            if wokenEarly { continue }

            await execute(trigger: .schedule)
            await emitStaleWarningIfNeeded()
        }
    }

    /// Schläft `seconds` oder bis `wakeLoop()` den Schlaf abbricht.
    /// - Returns: `true`, wenn der Schlaf durch ein Wake-Event verkürzt wurde.
    ///
    /// Bewusst ein abbrechbarer Task und keine TaskGroup mit einem
    /// Continuation-Waiter: `withCheckedContinuation` ignoriert Cancellation,
    /// die Gruppe hätte also am Ende auf einen Waiter gewartet, den niemand mehr
    /// fortsetzt — der Loop kam aus seinem ersten abgelaufenen Schlaf nie zurück
    /// und pollte danach nie wieder.
    private func sleepUntilWakeOrTimeout(seconds: TimeInterval) async -> Bool {
        let task = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(seconds)) }
        sleepTask = task
        await task.value
        if sleepTask == task { sleepTask = nil }
        return task.isCancelled
    }

    /// Beendet den laufenden Intervall-Schlaf des Loops sofort.
    private func wakeLoop() {
        sleepTask?.cancel()
    }

    private func nextInterval() -> TimeInterval {
        let index = min(consecutiveNoChangeCycles, policy.backoffIntervals.count - 1)
        return policy.backoffIntervals[index]
    }

    private func execute(trigger: SyncTrigger) async {
        let state = await readState()
        guard state.isOnline else { return }
        if isExecuting {
            pendingTrigger = trigger
            return
        }
        isExecuting = true
        defer { isExecuting = false }
        var next: SyncTrigger? = trigger
        while let current = next {
            let result = await runSync(current)
            if result.changedCount > 0 {
                consecutiveNoChangeCycles = 0
            } else {
                consecutiveNoChangeCycles += 1
            }
            next = pendingTrigger
            pendingTrigger = nil
        }
    }

    private func emitStaleWarningIfNeeded() async {
        let state = await readState()
        guard state.isOnline, let lastSync = state.lastSyncDate else { return }
        if Date().timeIntervalSince(lastSync) > policy.staleWarningThreshold {
            await MainActor.run {
                NotificationCenter.default.post(name: .syncStaleWarning, object: nil)
            }
        }
    }
}

enum SyncTransport: String, Codable, Sendable {
    case none
    case initial
    case stream
    case polling
}

struct SyncRunResult: Sendable {
    let changedCount: Int
    let transport: SyncTransport
    /// Counts written into the Sync-Log for this run.
    var uploadedCount: Int = 0
    var duplicateCount: Int = 0
    var failedCount: Int = 0
    var checksumMismatchCount: Int = 0
    var errorMessage: String? = nil
    var durationSeconds: Double = 0
}

/// Orchestrates metadata sync between the Immich server and local SwiftData store.
@Observable
@MainActor
final class SyncEngine {
    var syncProgress: Double = 0        // 0.0 – 1.0
    /// True while a stream-based sync runs — no chunk-level progress available → show indeterminate bar
    var syncIsStreaming = false
    var syncStatus: String = ""
    var isSyncing = false
    /// True while a background-only operation runs that shouldn't show an overly technical
    /// status label to the user.
    var isSilentBackground = false
    var syncError: String?
    var currentTransport: SyncTransport = .none

    /// User-facing status text used by compact UI surfaces when a phase does not
    /// provide a granular `syncStatus` yet.
    var visibleSyncStatus: String {
        if !syncStatus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return syncStatus
        }
        if syncIsStreaming {
            return "Live-Sync verarbeitet Aenderungen…"
        }
        if syncProgress > 0 {
            return "Synchronisiere Mediathek…"
        }
        return "Synchronisation wird vorbereitet…"
    }

    /// Last successful sync timestamp — cached `@Observable` property updated whenever SyncState changes
    var lastSyncDate: Date?

    let apiClient: ImmichAPIClient
    let modelContext: ModelContext
    let gridIndex: GridIndexStore
    let albumMembership: AlbumMembershipStore
    /// Optional stream client — uses session token auth for efficient sync
    var syncStreamClient: SyncStreamClient?
    private var currentSessionToken: String?
    /// Store-Reset und Papierkorb-Korruption sind persistente Schäden, die schon beim
    /// ersten Sync nach dem App-Start sichtbar sind. Sobald einmal erfolgreich geprüft,
    /// sparen wir die `fetchCount`-Scans über 100 000+ `CachedAsset` auf dem `@MainActor`
    /// in allen folgenden 30–60-s-Zyklen.
    private var hasCheckedStoreReset = false
    var hasCheckedTrashCorruption = false
    /// Letzter Lauf der Zusatz-Abgleiche (Alben, Stacks, Datei-Cache-Housekeeping) im
    /// Stream-Pfad. Im Leerlauf (`.schedule` mit 0 Stream-Änderungen) reicht ein Abgleich
    /// alle 5 Minuten statt alle 30 s — WebSocket-Events (`.push`), `.launch`, `.manual`,
    /// `.foreground` und `.reconnect` laufen weiterhin sofort.
    var lastAuxiliarySyncAt: Date?
    static let idleAuxiliaryCooldown: TimeInterval = 300

    static func shouldRunAuxiliarySync(
        trigger: SyncTrigger,
        streamChangedCount: Int,
        lastAuxiliarySyncAt: Date?,
        now: Date = Date()
    ) -> Bool {
        if trigger != .schedule || streamChangedCount > 0 { return true }
        guard let last = lastAuxiliarySyncAt else { return true }
        return now.timeIntervalSince(last) >= idleAuxiliaryCooldown
    }

    init(
        apiClient: ImmichAPIClient,
        modelContext: ModelContext,
        sessionToken: String? = nil,
        gridIndex: GridIndexStore = .shared,
        albumMembership: AlbumMembershipStore = .shared
    ) {
        self.apiClient = apiClient
        self.modelContext = modelContext
        self.gridIndex = gridIndex
        self.albumMembership = albumMembership
        self.currentSessionToken = sessionToken
        self.lastSyncDate = (try? modelContext.fetch(FetchDescriptor<SyncState>()).first)?.lastSyncTimestamp
        if let sessionToken {
            self.syncStreamClient = SyncStreamClient(
                baseURL: apiClient.baseURL,
                sessionToken: sessionToken,
                sessionConfiguration: apiClient.sessionConfiguration
            )
            AppLogger.sync.info("Sync Stream client initialized (session auth available)")
        } else {
            // Ohne diese Zeile ist der Polling-Only-Betrieb nur an
            // `streamAuthAvailable` im persistierten SyncState zu erkennen — also
            // praktisch nur per SQLite-Blick in den Store.
            AppLogger.sync.info("Sync Stream nicht verfügbar (kein Session-Token, z. B. bei API-Key-Auth) — jeder Sync läuft über Polling")
        }
    }

    /// Aktualisiert den Session-Token nach einem Hintergrund-Connect beim Kaltstart,
    /// ohne die laufende SyncEngine-Instanz ersetzen zu müssen.
    func updateSessionToken(_ sessionToken: String?) {
        guard sessionToken != currentSessionToken else { return }
        currentSessionToken = sessionToken
        syncStreamClient?.invalidate()
        if let sessionToken {
            syncStreamClient = SyncStreamClient(
                baseURL: apiClient.baseURL,
                sessionToken: sessionToken,
                sessionConfiguration: apiClient.sessionConfiguration
            )
        } else {
            syncStreamClient = nil
        }
    }

    /// Baut den `SyncStreamClient` nach einem Routenwechsel (`Lokal` ↔ `Remote`) auf
    /// der neuen `apiClient.baseURL` neu auf.
    func refreshStreamClientRoute() {
        guard let sessionToken = currentSessionToken else { return }
        syncStreamClient?.invalidate()
        syncStreamClient = SyncStreamClient(
            baseURL: apiClient.baseURL,
            sessionToken: sessionToken,
            sessionConfiguration: apiClient.sessionConfiguration
        )
    }

    // MARK: - Public API

    /// Determine sync strategy and execute.
    func syncIfNeeded() async -> SyncRunResult {
        await performSync(trigger: .launch)
    }

    /// Force a full delta sync now (for "Sync Now" button in Settings)
    func syncNow() async -> SyncRunResult {
        await performSync(trigger: .manual)
    }

    /// Ob der SwiftData-Store zurückgesetzt wurde, während der Grid-Index überlebt hat.
    ///
    /// - Parameter cachedCount: `nil` heißt **nicht lesbar**. Dann wird *kein* Reset
    ///   angenommen.
    ///
    ///   Zuvor stand am Aufrufer `(try? …) ?? 0`: Ein fehlgeschlagener Zugriff sah
    ///   damit aus wie ein leerer Store und löste einen vollständigen Neuabgleich der
    ///   ganzen Bibliothek aus — bei 155 000 Assets Minuten Arbeit. Zusätzlich wurde
    ///   `exifBackfillCompletedAt` geleert, was den EXIF-Backfill neu anwirft und
    ///   solange den Smart-Album-Mirror anhält (siehe dessen v8-Tor).
    ///
    ///   Die Gegenseite fällt schon sicher aus: `totalAssetCount()` liefert bei einem
    ///   Lesefehler `0`, und `gridCount > 500` ist dann falsch. Nur die SwiftData-Seite
    ///   fiel in die zerstörerische Richtung.
    static func storeLooksReset(cachedCount: Int?, gridCount: Int, isInitialSyncComplete: Bool) -> Bool {
        guard isInitialSyncComplete, let cachedCount else { return false }
        // Schwellenwert aus `GridIndexStore` statt eigener Zahlen: Dieselbe Rechnung
        // steht dort im EXIF-v8-Backfill, und ihr Kommentar verlangt, dass beide
        // Stellen dieselbe Vorstellung von „deutlich weniger" haben.
        return GridIndexStore.swiftDataLooksSmaller(cachedCount: cachedCount, gridCount: gridCount)
    }

    func performSync(trigger: SyncTrigger) async -> SyncRunResult {
        guard !isSyncing else {
            return SyncRunResult(changedCount: 0, transport: currentTransport)
        }
        isSyncing = true
        defer { isSyncing = false }

        let start = Date()
        let syncState = fetchOrCreateSyncState()
        var result: SyncRunResult

        // Guard: detect SwiftData-store-reset (e.g. after migration failure).
        // If the GridIndex has significantly more assets than CachedAsset, the
        // SwiftData store was wiped but the SQLite index survived → force full re-sync
        // so EXIF data (cameraModel, city, country, …) gets repopulated.
        // `try?` liefert `nil` für „nicht lesbar" — das ist **nicht** dasselbe wie
        // „leer", und der Unterschied entscheidet hier über einen Komplett-Neuabgleich.
        if !hasCheckedStoreReset {
            let container = modelContext.container
            let gridIndex = self.gridIndex
            let (cachedCount, gridCount) = await Task.detached(priority: .utility) {
                let bg = ModelContext(container)
                let cached = try? bg.fetchCount(FetchDescriptor<CachedAsset>())
                let grid = gridIndex.totalAssetCount()
                return (cached, grid)
            }.value
            let storeWasReset = Self.storeLooksReset(
                cachedCount: cachedCount,
                gridCount: gridCount,
                isInitialSyncComplete: syncState.isInitialSyncComplete
            )
            if cachedCount == nil {
                AppLogger.sync.error("Store-Reset-Erkennung übersprungen: CachedAsset-Zählung nicht lesbar")
            } else {
                hasCheckedStoreReset = true
            }

            if storeWasReset {
                AppLogger.sync.warning("Store-reset detected (cached=\(cachedCount ?? -1), grid=\(gridCount)) — forcing full re-sync to restore EXIF data")
                syncState.isInitialSyncComplete = false
                syncState.exifBackfillCompletedAt = nil
            }
        }

        // Beginnt nach der Store-Reset-Prüfung: Deren `fetchCount` über alle
        // `CachedAsset` läuft zwar ebenfalls je Zyklus, gehört aber in die
        // Zeitprofil-Spur, nicht in die Dauer des Syncs.
        let signpostID = OSSignpostID(log: AppLogger.dataPerf)
        let delta = syncState.isInitialSyncComplete
        os_signpost(.begin, log: AppLogger.dataPerf, name: "Sync", signpostID: signpostID,
                    "%{public}s %{public}s", delta ? "delta" : "initial", trigger.rawValue)

        if delta {
            result = await performDeltaSync(syncState: syncState, trigger: trigger)
        } else {
            result = await performInitialSync(syncState: syncState)
        }
        os_signpost(.end, log: AppLogger.dataPerf, name: "Sync", signpostID: signpostID,
                    "%d changed", result.changedCount)
        result.durationSeconds = Date().timeIntervalSince(start)
        result.errorMessage = syncError

        // Persist log entry
        let entry = SyncLogEntry(
            kind: .sync,
            trigger: trigger.rawValue,
            transport: result.transport,
            changedCount: result.changedCount,
            uploadedCount: result.uploadedCount,
            duplicateCount: result.duplicateCount,
            failedCount: result.failedCount,
            checksumMismatchCount: result.checksumMismatchCount,
            durationSeconds: result.durationSeconds,
            errorMessage: result.errorMessage
        )
        SyncLogStore.shared.append(entry)

        // Der frühere Voll-Backfill lief hier — einmalig im App-Leben, über die gesamte
        // Bibliothek, mit einer SwiftData-Einzelabfrage pro Asset. Ersetzt durch EXIF
        // direkt im Stream (`AssetExifsV1`) für laufende Änderungen und die manuell
        // auslösbare Reparatur in den Einstellungen für den Altbestand.

        return result
    }

    // MARK: - Helpers

    private func fetchOrCreateSyncState() -> SyncState {
        let descriptor = FetchDescriptor<SyncState>()
        if let existing = try? modelContext.fetch(descriptor).first {
            return existing
        }
        let state = SyncState()
        modelContext.insert(state)
        try? modelContext.save()
        return state
    }

    private func decodeAckMap(_ serialized: String) -> [String: String] {
        guard let data = serialized.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func encodeAckMap(_ value: [String: String]) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// EXIF ändert kein gerendertes Bild — Metadaten-IDs invalidieren keine
    /// Bild-Caches. Deshalb getrennte Schlüssel: `ids` sind Asset-Upserts/Deletes/
    /// Edits (Cache-Invalidierung darf NUR diese lesen), `metadataIds` sind reine
    /// EXIF-Änderungen (Daten-/Grid-Refresh braucht die Vereinigung aus beiden).
    func postChangedNotification(ids: [String], metadataIds: [String] = []) {
        guard !ids.isEmpty || !metadataIds.isEmpty else { return }
        NotificationCenter.default.post(
            name: .syncAssetsChanged,
            object: nil,
            userInfo: ["ids": ids, "metadataIds": metadataIds]
        )
    }

    func markFallbackReason(error: Error, syncState: SyncState) -> String {
        if case let SyncStreamError.httpError(code, _) = error {
            if code == 404 || code == 501 {
                syncState.serverSupportsStream = false
                syncState.syncTransport = .polling
                try? modelContext.save()
                return "stream unsupported"
            }
            if code == 403 || code == 401 {
                syncState.streamAuthAvailable = false
                syncState.syncTransport = .polling
                try? modelContext.save()
                return "stream auth unavailable"
            }
        }
        if case SyncStreamError.authRequired = error {
            syncState.streamAuthAvailable = false
            syncState.syncTransport = .polling
            try? modelContext.save()
            return "stream auth required"
        }
        return "transient stream error"
    }
}
